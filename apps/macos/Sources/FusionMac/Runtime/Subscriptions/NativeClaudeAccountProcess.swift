import Darwin
import Foundation

/// Owns the pinned auth process and its short-lived security helpers in one
/// process group. Retains the unreaped leader until no live group members remain.
/// Text turns use an independently restricted no-tools launch. This does not
/// promise containment of an arbitrary malicious executable.
final class NativeClaudeAccountProcess: @unchecked Sendable {
    typealias SettlementObservation = NativeOwnedProcessState.SettlementObservation
    typealias VendorImageAdmission = (NativeVendorProgram, NativeVendorExec.Vendor) throws -> NativeVendorExec.Image

    private let vendorExecutable: URL?
    private let sideChatDirectory: NativeSubscriptionRunDirectory?
    private var runRegistrationFailed = false
    private let ownership: NativeOwnedProcessState
    private let writeLock = NSLock()
    private var inputClosed = false
    private var outputClosed = false
    private var ioUnknown = false
    private let image: NativeVendorExec.Image?
    private let imageLock = NSLock()
    private var imageVerified = false
#if DEBUG && !FUSION_RELEASE_BUILD
    private var fixtureAttestation: (@Sendable () throws -> Void)?
    func installSyntheticRunningAttestation(_ check: @escaping @Sendable () throws -> Void) {
        imageLock.withLock { precondition(!imageVerified); fixtureAttestation = check }
    }
#endif
    let input: Pipe
    let output: Pipe

    init(executable: URL, arguments: [String], directory: URL, environment: [String: String] = [:], lifetime: (any Sendable)? = nil,
         waitForExit: @escaping @Sendable (pid_t, UnsafeMutablePointer<siginfo_t>) -> Int32 = { waitid(P_PID, id_t($0), $1, WEXITED | WNOHANG | WNOWAIT) },
         reap: @escaping @Sendable (pid_t, UnsafeMutablePointer<Int32>) -> pid_t = { waitpid($0, $1, WNOHANG) },
         signalGroup: @escaping @Sendable (pid_t, Int32) -> Int32 = { kill(-$0, $1) },
         vendorProgram: NativeVendorProgram? = nil,
         sideChatDirectory: NativeSubscriptionRunDirectory? = nil,
         vendorImageAdmission: VendorImageAdmission = NativeVendorExec.Image.init(program:vendor:)) throws {
        guard executable.isFileURL, executable.path.hasPrefix("/"), !executable.path.contains("\0"),
              directory.isFileURL, !directory.path.contains("\0"),
              sideChatDirectory == nil || vendorProgram != nil,
              arguments.count <= 64, arguments.allSatisfy({ $0.utf8.count <= 4096 && !$0.contains("\0") })
        else { throw NativeClaudeAccountError.invalidRequest }
        self.sideChatDirectory = sideChatDirectory
        vendorExecutable = vendorProgram?.executable
        image = try vendorProgram.map { try vendorImageAdmission($0, .claude) }
        let arguments = try vendorProgram.map { try NativeVendorExec.wrapperArguments(arguments, program: $0.executable,
            requiresParentAdmission: sideChatDirectory != nil) } ?? arguments
        input = Pipe(); output = Pipe()
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw NativeClaudeAccountError.launchFailed }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { throw NativeClaudeAccountError.launchFailed }
        defer { posix_spawnattr_destroy(&attributes) }
        let spawnFlags = Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP)
        guard posix_spawnattr_setflags(&attributes, spawnFlags) == 0,
              posix_spawnattr_setpgroup(&attributes, 0) == 0 else {
            throw NativeClaudeAccountError.launchFailed
        }
        let read = fcntl(input.fileHandleForReading.fileDescriptor, F_DUPFD_CLOEXEC, 3)
        let write = fcntl(output.fileHandleForWriting.fileDescriptor, F_DUPFD_CLOEXEC, 3)
        guard read >= 3, write >= 3 else {
            if read >= 0 { Darwin.close(read) }; if write >= 0 { Darwin.close(write) }
            throw NativeClaudeAccountError.launchFailed
        }
        defer { Darwin.close(read); Darwin.close(write) }
        guard posix_spawn_file_actions_adddup2(&actions, read, STDIN_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, write, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_addclose(&actions, read) == 0,
              posix_spawn_file_actions_addclose(&actions, write) == 0,
              "/dev/null".withCString({ posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, $0, O_WRONLY, 0) }) == 0,
              directory.path.withCString({ posix_spawn_file_actions_addchdir_np(&actions, $0) }) == 0
        else { throw NativeClaudeAccountError.launchFailed }
        var argv = ([executable.path] + arguments).map { strdup($0) }
        guard argv.allSatisfy({ $0 != nil }) else {
            argv.forEach { free($0) }; throw NativeClaudeAccountError.launchFailed
        }
        defer { argv.forEach { free($0) } }
        argv.append(nil)
        // Explicit values only; never inherit this app's account environment.
        let allowedEnvironment: Set<String> = ["HOME", "TMPDIR", "PATH", "LANG", "CLAUDE_CONFIG_DIR", "CLAUDE_CODE_TMPDIR", "CLAUDE_CODE_ENTRYPOINT", "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC", "CLAUDE_CODE_MAX_OUTPUT_TOKENS"]
        guard Set(environment.keys).isSubset(of: allowedEnvironment), environment.values.allSatisfy({ !$0.contains("\0") && $0.utf8.count <= 4096 })
        else { throw NativeClaudeAccountError.invalidRequest }
        var env = environment.sorted { $0.key < $1.key }.map { strdup("\($0.key)=\($0.value)") }
        guard env.allSatisfy({ $0 != nil }) else { env.forEach { free($0) }; throw NativeClaudeAccountError.launchFailed }
        defer { env.forEach { free($0) } }
        env.append(nil)
        for fd in [input.fileHandleForWriting.fileDescriptor, output.fileHandleForReading.fileDescriptor] {
            let flags = fcntl(fd, F_GETFL)
            guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { throw NativeClaudeAccountError.launchFailed }
        }
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            throw NativeClaudeAccountError.launchFailed
        }
        var child: pid_t = 0
        let spawned = executable.path.withCString { path in
            argv.withUnsafeMutableBufferPointer { argv in
                env.withUnsafeMutableBufferPointer { env in
                    posix_spawn(&child, path, &actions, &attributes, argv.baseAddress!, env.baseAddress!)
                }
            }
        }
        guard spawned == 0, child > 0 else { throw NativeClaudeAccountError.launchFailed }
        ownership = NativeOwnedProcessState(adoptingUnreapedPID: child, lifetime: lifetime,
            waitForExit: waitForExit, reap: reap, signalGroup: signalGroup)
        if let sideChatDirectory {
            do {
                try sideChatDirectory.recordChildLaunch(pid: child)
                let deadline = ContinuousClock.now.advanced(by: .seconds(1))
                try writeLock.withLock {
                    try writeLocked(Data([NativeVendorExec.parentAdmissionByte])) {
                        guard ContinuousClock.now < deadline else { throw NativeClaudeAccountError.writeFailed }
                    }
                }
            } catch {
                // Return the adopted child so the account can join its exact drain.
                runRegistrationFailed = true
                ownership.stop()
            }
        }
        try? input.fileHandleForReading.close(); try? output.fileHandleForWriting.close()
    }
    func ensureRunningVendor() throws {
        try imageLock.withLock {
            guard !runRegistrationFailed else { throw NativeClaudeAccountError.privateState }
            if imageVerified { return }
            guard let image else { return }
#if DEBUG && !FUSION_RELEASE_BUILD
            if let fixtureAttestation {
                try fixtureAttestation()
                imageVerified = true
                return
            }
#endif
            guard ownership.resumeAttestedVendor(image, beforeResume: { pid in
                if let sideChatDirectory, let vendorExecutable {
                    try sideChatDirectory.persistChild(pid: pid, executable: vendorExecutable)
                }
            }) else { throw NativeClaudeAccountError.unsupportedVersion }
            imageVerified = true
        }
    }

    var isStopping: Bool { ownership.isStopping }
    var hasExited: Bool { ownership.hasExited }
    var settlementObservation: SettlementObservation { ownership.settlementObservation }
    func retainsLease(_ lease: NativeClaudeStateLease) -> Bool { ownership.retainsLifetime(lease) }
    func stop() { ownership.stop() }
    func killIfRunning() { ownership.killIfRunning() }
    func write(_ bytes: Data) throws {
        try ensureRunningVendor()
        writeLock.lock(); defer { writeLock.unlock() }
        guard !inputClosed else { throw NativeClaudeAccountError.writeFailed }
        // Preserve auth/text's one-second allowance after acquiring the writer.
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        try writeLocked(bytes, checkProgress: {
            guard ContinuousClock.now < deadline else { throw NativeClaudeAccountError.writeFailed }
        })
    }
    /// Workspace callers supply their fixed run deadline and synchronous
    /// cancellation/budget check. Partial failures are not safe to replay; the
    /// caller must stop and drain this exact child before releasing ownership.
    func write(_ bytes: Data, deadline: ContinuousClock.Instant,
               checkProgress: @Sendable () throws -> Void) throws {
        try writeWithChecks(bytes) {
            try checkProgress()
            guard ContinuousClock.now < deadline else { throw NativeClaudeAccountError.writeFailed }
        }
    }

    /// Workspace writes use the original approval-aware admission throughout
    /// lock contention and partial I/O. No new wall-clock allowance is created.
    func write(_ bytes: Data, admission: NativeSubscriptionCancellationAdmission,
               checkProgress: @Sendable () throws -> Void) throws {
        try writeWithChecks(bytes) {
            try admission.check()
            try checkProgress()
        }
    }

    private func writeWithChecks(_ bytes: Data, checkProgress: @Sendable () throws -> Void) throws {
        try ensureRunningVendor()
        // Unlike the legacy wrapper, waiting for another writer must consume
        // this caller's existing deadline and remain cancellation-responsive.
        while true {
            try checkProgress()
            guard !isStopping else { throw NativeClaudeAccountError.cancelled }
            if writeLock.try() { break }
            usleep(1_000)
        }
        defer { writeLock.unlock() }
        guard !inputClosed else { throw NativeClaudeAccountError.writeFailed }
        try writeLocked(bytes, checkProgress: checkProgress)
    }
    /// Only entered while writeLock is held. Neither deadline nor byte offset
    /// is reset after EAGAIN, EINTR or a successful partial write.
    private func writeLocked(_ bytes: Data, checkProgress: @Sendable () throws -> Void) throws {
        let fd = input.fileHandleForWriting.fileDescriptor
        try bytes.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                try checkProgress()
                guard !isStopping else { throw NativeClaudeAccountError.cancelled }
                let count = Darwin.write(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                if count > 0 { offset += count }
                else if count < 0 && (errno == EINTR || errno == EAGAIN) { usleep(1_000) }
                else { throw NativeClaudeAccountError.writeFailed }
            }
        }
    }
    func closeInput() throws {
        writeLock.lock(); defer { writeLock.unlock() }
        guard !inputClosed else { return }
        inputClosed = true
        do { try input.fileHandleForWriting.close() }
        catch { ioUnknown = true; throw error }
    }
    /// Account/workspace outside owners call this only after every original I/O
    /// user has returned. A failed close is never retried against a reused FD.
    func closeOwnedIOAfterJoin() -> NativeRuntimeCleanupState {
        writeLock.withLock {
            if !inputClosed {
                inputClosed = true
                do { try input.fileHandleForWriting.close() } catch { ioUnknown = true }
            }
            if !outputClosed {
                outputClosed = true
                do { try output.fileHandleForReading.close() } catch { ioUnknown = true }
            }
            return ioUnknown ? .ownershipUnknown : .settled
        }
    }
    var physicalCleanupState: NativeRuntimeCleanupState {
        switch settlementObservation {
        case .confirmed: return .settled
        case .pending: return .pending
        case .ownershipUnknown: return .ownershipUnknown
        }
    }
    func drainState() async -> NativeRuntimeCleanupState {
        _ = await drain()
        return physicalCleanupState
    }
    var exitCode: Int32? { ownership.exitCode }
    func readAvailable() throws -> Data? {
        try ensureRunningVendor()
        var bytes = [UInt8](repeating: 0, count: 4096)
        let count = Darwin.read(output.fileHandleForReading.fileDescriptor, &bytes, bytes.count)
        if count > 0 { return Data(bytes.prefix(count)) }
        if count == 0 { return nil }
        if errno == EAGAIN || errno == EINTR { return Data() }
        throw NativeClaudeAccountError.childExited
    }
    func drain() async -> Bool {
        stop()
        try? await Task.sleep(for: .milliseconds(150))
        killIfRunning()
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !hasExited {
            guard ContinuousClock.now < deadline else {
                // The caller reports incomplete cleanup; this exact child stays
                // retained by a low-frequency reaper, with no late PID signals.
                Task.detached { [self] in
                    while !hasExited { try? await Task.sleep(for: .seconds(1)) }
                }
                return false
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }
}
