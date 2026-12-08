import Darwin
import Foundation
import OSLog

enum NativeCodexChildExitObservation: Equatable, Sendable {
    case running, exited(Int32), signalled(Int32), ownershipUnknown(Int32)
    static func observe(result: pid_t, expectedPID: pid_t, status: Int32, error: Int32) -> Self {
        if result == expectedPID {
            let signal = status & 0x7f
            if signal == 0 { return .exited((status >> 8) & 0xff) }
            // Stopped/traced/continued reports do not prove termination/reaping.
            if signal == 0x7f { return .running }
            return .signalled(signal)
        }
        if result < 0 && error != EINTR { return .ownershipUnknown(error) }
        return .running
    }
}

/// Direct child only. No claim of descendant containment.
/// waitpid and signalling share a lock so a reaped PID is never signalled later.
final class NativeCodexChildProcess: @unchecked Sendable {
    private let lock = NSLock()
    typealias WaitForChild = @Sendable (pid_t, UnsafeMutablePointer<Int32>, Int32) -> pid_t
    typealias ImageAdmission = @Sendable (NativeVendorProgram, NativeVendorExec.Vendor) throws -> NativeVendorExec.Image
    private let waitForChild: WaitForChild
    private let signalChild: @Sendable (pid_t, Int32) -> Int32
    private let pid: pid_t
    private var observation: NativeCodexChildExitObservation = .running
    private var stopping = false
    private let vendorImage: NativeVendorExec.Image?
    private var verifiedRunning = false
#if DEBUG && !FUSION_RELEASE_BUILD
    private var fixtureAttestation: (@Sendable () throws -> Void)?
    func installSyntheticRunningAttestation(_ check: @escaping @Sendable () throws -> Void) {
        lock.withLock { precondition(!verifiedRunning); fixtureAttestation = check }
    }
#endif
    private let runDirectory: NativeSubscriptionRunDirectory?
    private let vendorExecutable: URL?
    private var runRecordFailed = false
    private let resources: NativeCodexChildResources

    init(executable: URL, arguments: [String], directory: URL, environment: [String: String] = [:], lifetime: (any Sendable)? = nil, waitForChild: @escaping WaitForChild = { Darwin.waitpid($0, $1, $2) }, closeSpawnDescriptor: @escaping @Sendable (Int32) -> Int32 = { Darwin.close($0) }, resources suppliedResources: NativeCodexChildResources? = nil, signalChild: @escaping @Sendable (pid_t, Int32) -> Int32 = { Darwin.kill($0, $1) }, vendorProgram: NativeVendorProgram? = nil,
         imageAdmission: ImageAdmission = NativeVendorExec.Image.init(program:vendor:),
         admitSpawn: @Sendable () throws -> Void = {}) throws {
        let profileIndex = arguments.firstIndex(of: "-p").map { $0 + 1 }
        guard executable.isFileURL, executable.path.hasPrefix("/"), !executable.path.contains("\0"),
              directory.isFileURL, !directory.path.contains("\0"),
              arguments.count <= 64, arguments.enumerated().allSatisfy({ index, argument in
                  argument.utf8.count <= (index == profileIndex ? 32_768 : 4096) && !argument.contains("\0")
              })
        else { throw NativeCodexTransportError.invalidRequest }
        let disposableRun = (lifetime as? NativeCodexStateLease)?.runDirectory
        guard disposableRun == nil || vendorProgram != nil else { throw NativeCodexTransportError.invalidRequest }
        runDirectory = disposableRun
        vendorExecutable = vendorProgram?.executable
        self.waitForChild = waitForChild
        self.signalChild = signalChild
        vendorImage = try vendorProgram.map { try imageAdmission($0, .codex) }
        let arguments = try vendorProgram.map { try NativeVendorExec.wrapperArguments(arguments, program: $0.executable, requiresParentAdmission: disposableRun != nil) } ?? arguments
        let resources = suppliedResources ?? NativeCodexChildResources(lifetime: lifetime, closeSpawnDescriptor: closeSpawnDescriptor)
        self.resources = resources
        let input = resources.input, output = resources.output
        do {
            try resources.configureIO()
            var actions: posix_spawn_file_actions_t?
            var attributes: posix_spawnattr_t?
            guard posix_spawn_file_actions_init(&actions) == 0 else { throw NativeCodexTransportError.launchFailed }
            defer { posix_spawn_file_actions_destroy(&actions) }
            guard posix_spawnattr_init(&attributes) == 0 else { throw NativeCodexTransportError.launchFailed }
            defer { posix_spawnattr_destroy(&attributes) }
            guard posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0 else {
                throw NativeCodexTransportError.launchFailed
            }
            let read = fcntl(input.fileHandleForReading.fileDescriptor, F_DUPFD_CLOEXEC, 3)
            let write = fcntl(output.fileHandleForWriting.fileDescriptor, F_DUPFD_CLOEXEC, 3)
            if read >= 3 { resources.spawnDescriptors.adopt(read) }
            if write >= 3 { resources.spawnDescriptors.adopt(write) }
            guard read >= 3, write >= 3 else {
                throw NativeCodexTransportError.launchFailed
            }
            defer { resources.spawnDescriptors.closeAll() }
            guard posix_spawn_file_actions_adddup2(&actions, read, STDIN_FILENO) == 0,
                  posix_spawn_file_actions_adddup2(&actions, write, STDOUT_FILENO) == 0,
                  posix_spawn_file_actions_addclose(&actions, read) == 0,
                  posix_spawn_file_actions_addclose(&actions, write) == 0,
                  "/dev/null".withCString({ posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, $0, O_WRONLY, 0) }) == 0,
                  directory.path.withCString({ posix_spawn_file_actions_addchdir_np(&actions, $0) }) == 0
            else { throw NativeCodexTransportError.launchFailed }
            var argv = ([executable.path] + arguments).map { strdup($0) }
            guard argv.allSatisfy({ $0 != nil }) else {
                argv.forEach { free($0) }; throw NativeCodexTransportError.launchFailed
            }
            defer { argv.forEach { free($0) } }
            argv.append(nil)
            // Explicit values only; never inherit this app's account environment.
            let allowedEnvironment: Set<String> = ["HOME", "TMPDIR", "PATH", "LANG"]
            guard Set(environment.keys).isSubset(of: allowedEnvironment), environment.values.allSatisfy({ !$0.contains("\0") && $0.utf8.count <= 4096 })
            else { throw NativeCodexTransportError.invalidRequest }
            var env = environment.sorted { $0.key < $1.key }.map { strdup("\($0.key)=\($0.value)") }
            guard env.allSatisfy({ $0 != nil }) else { env.forEach { free($0) }; throw NativeCodexTransportError.launchFailed }
            defer { env.forEach { free($0) } }
            env.append(nil)
            var child: pid_t = 0
            try admitSpawn()
            let spawned = executable.path.withCString { path in
                argv.withUnsafeMutableBufferPointer { argv in
                    env.withUnsafeMutableBufferPointer { env in
                        posix_spawn(&child, path, &actions, &attributes, argv.baseAddress!, env.baseAddress!)
                    }
                }
            }
            guard spawned == 0, child > 0 else { throw NativeCodexTransportError.launchFailed }
            pid = child
            if let runDirectory {
                do {
                    try runDirectory.recordChildLaunch(pid: child)
                    try resources.io!.write(Data([NativeVendorExec.parentAdmissionByte]), isCancelled: { false })
                } catch {
                    runRecordFailed = true
                    _ = signalChild(child, SIGKILL)
                }
            }
            resources.closeChildSides()
        } catch {
            resources.closeUnspawned()
            if suppliedResources == nil { resources.retainUncertainCleanup() }
            throw error
        }
    }
    deinit {
        // No synchronous read/write can still be using self during deinit.
        resources.closeParentAfterIOJoined()
        resources.retainUncertainCleanup()
    }
    var isStopping: Bool { lock.withLock { stopping } }
    var hasExited: Bool {
        switch exitObservation { case .exited,.signalled: true; case .running,.ownershipUnknown: false }
    }
    var exitObservation: NativeCodexChildExitObservation { lock.withLock { refresh(); return observation } }
    private func refresh() {
        guard observation == .running else { return }
        var value: Int32 = 0
        let result = waitForChild(pid, &value, WNOHANG)
        observation = .observe(result: result, expectedPID: pid, status: value, error: errno)
    }
    func stop() {
        lock.withLock {
            guard !stopping else { return }
            stopping = true
            refresh()
            if observation == .running { _ = signalChild(pid, SIGTERM) }
        }
    }
    func killIfRunning() {
        lock.withLock { refresh(); if observation == .running { _ = signalChild(pid, SIGKILL) } }
    }
    func ensureRunningVendor() throws {
        try lock.withLock {
            guard !runRecordFailed else { throw NativeCodexTransportError.launchFailed }
            if verifiedRunning { return }
            guard let vendorImage else { return }
#if DEBUG && !FUSION_RELEASE_BUILD
            if let fixtureAttestation {
                try fixtureAttestation()
                verifiedRunning = true
                return
            }
#endif
            guard vendorImage.awaitReplacement(pid: pid, alive: {
                refresh()
                return observation == .running && !stopping
            }) else {
                switch observation {
                case .exited(let status):
                    Self.launchLog.error("stage=running-image-attestation code=child-exit status=\(status, privacy: .public)")
                case .signalled(let signal):
                    Self.launchLog.error("stage=running-image-attestation code=child-signal status=\(signal, privacy: .public)")
                case .ownershipUnknown:
                    Self.launchLog.error("stage=running-image-attestation code=ownership-unknown")
                case .running:
                    Self.launchLog.error("stage=running-image-attestation code=not-verified")
                }
                throw NativeCodexTransportError.unsupportedVersion
            }
            if let runDirectory, let vendorExecutable { try runDirectory.persistChild(pid: pid, executable: vendorExecutable) }
            guard signalChild(pid, SIGCONT) == 0 else {
                Self.launchLog.error("stage=resume-attested-image code=signal-failed")
                throw NativeCodexTransportError.unsupportedVersion
            }
            verifiedRunning = true
        }
    }

    var vendorWasVerified: Bool { lock.withLock { vendorImage != nil && verifiedRunning && !stopping } }
    private static let launchLog = Logger(subsystem: "com.obsidian-raven.fusion.mac.app", category: "CodexLaunch")

    func write(_ bytes: Data) throws {
        try ensureRunningVendor()
        do { try resources.io!.write(bytes, isCancelled: { self.isStopping || self.exitObservation != .running }) }
        catch NativeRuntimeError.cancelled { throw NativeCodexTransportError.cancelled }
        catch { throw NativeCodexTransportError.writeFailed }
    }
    func readChunk() throws -> Data? {
        try ensureRunningVendor()
        do {
            return try resources.io!.readChunk(isCancelled: {
                if self.isStopping { return true }
                if case .ownershipUnknown = self.exitObservation { return true }
                // A known natural exit is not EOF: drain buffered bytes first.
                return false
            })
        } catch {
            if isStopping { return nil }
            throw NativeCodexTransportError.childExited
        }
    }
    func closeInput() throws {
        resources.io!.closeWrite()
        guard resources.io!.writeCleanupState == .settled else { throw NativeCodexTransportError.writeFailed }
    }
    /// Only the outside connection observer may call this after all I/O roots join.
    func closePipesAfterIOJoined() { resources.closeParentAfterIOJoined() }
    var physicalCleanupState: NativeRuntimeCleanupState {
        let pipes = resources.cleanupState
        if pipes == .ownershipUnknown { return .ownershipUnknown }
        switch exitObservation {
        case .ownershipUnknown: return .ownershipUnknown
        case .running: return .pending
        case .exited, .signalled: return pipes
        }
    }
    /// Descriptor uncertainty must not stop safe reaping of an owned PID.
    var processWaitCleanupState: NativeRuntimeCleanupState {
        switch exitObservation {
        case .running: .pending
        case .ownershipUnknown: .ownershipUnknown
        case .exited, .signalled: .settled
        }
    }
    /// One bounded owned step. Unlike legacy drain(), this never creates a reaper.
    func retireWithoutReaper() async {
        stop()
        try? await Task.sleep(for: .milliseconds(150))
        killIfRunning()
        _ = await waitForExit(timeout: .seconds(2))
    }
    func waitForExit(timeout: Duration) async -> NativeCodexChildExitObservation {
        let deadline = ContinuousClock.now.advanced(by: max(.zero, min(timeout, .seconds(5))))
        while exitObservation == .running, ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(5)) } catch { break }
        }
        return exitObservation
    }
    /// Legacy workspace process-only observation; not physical pipe/task proof.
    func drain() async -> Bool {
        stop()
        try? await Task.sleep(for: .milliseconds(150))
        killIfRunning()
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !hasExited {
            if case .ownershipUnknown = exitObservation { return false }
            guard ContinuousClock.now < deadline else {
                // The caller reports incomplete cleanup; this exact child stays
                // retained by a low-frequency reaper, with no late PID signals.
                Task.detached { [self] in
                    while !hasExited {
                        if case .ownershipUnknown = exitObservation { return }
                        try? await Task.sleep(for: .seconds(1))
                    }
                }
                return false
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        // Lost wait ownership is terminal uncertainty, not a reaped child.
        // Do not keep a reaper that can never safely regain that ownership.
        if case .ownershipUnknown = exitObservation { return false }
        return true
    }
}
