import Darwin
import Foundation
import FusionCore
import FusionTerminalSupport
import Network

/// Manual-terminal process owner. Not an agent tool or a workspace sandbox.
actor NativeTerminalSession {
    enum State: String, Sendable { case starting, running, stopping, cleanupIncomplete, ownershipUnknown, exited }
    enum Failure: Error { case invalidDirectory, unavailable(Int32), staleSession, inputClosed, inputHeld, inputHoldMismatch, invalidGeometry }
    struct Snapshot: Sendable {
        let identity: TerminalSessionIdentity
        let state: State
        let pendingInputBytes: Int
        let pendingOutputBytes: Int
        let outputPaused: Bool
        let inputFrozen: Bool
        let inputHoldAttemptID: UUID?
        let exitStatus: Int32?
        let failure: String?
        let stoppedByUser: Bool
        let stopClosedUndrainedOutput: Bool
        let homeDisposition: NativeTerminalHome.Disposition
        let remoteStatus: NativeSSHPTYLink.Presentation?
        let remoteGap: Bool
        let remoteCanReconnect: Bool
    }

    nonisolated let identity: TerminalSessionIdentity
    /// Original direct child remains unreaped until attached-session observation
    /// permits settlement. Never give this PID to a renderer or model.
    nonisolated let originalPID: pid_t
    nonisolated let privateHome: URL
    nonisolated let shellSetup: NativeTerminalShellSetup
    nonisolated let shellPath: String
    nonisolated let sshHostID: UUID?
    nonisolated let supportsRemoteReattach: Bool
    private var sshLifetime: NativeSSHLaunch?
    private var remote: NativeSSHPTYLink?
    private var monitor: NWPathMonitor?
    private let homeOwner: NativeTerminalHome
    private var homeDisposition: NativeTerminalHome.Disposition = .inUse
    private var master: Int32
    private var report: Int32
    private var flow: TerminalByteFlow
    private var state: State = .starting
    private var inputHoldAttemptID: UUID?
    private var reportBytes = Data()
    private var reportEnded = false
    private var outputEnded = false
    private var reaped = false
    private var failure: String?
    private var exitStatus: Int32?
    private var stoppedByUser = false
    private var stoppedWithUndrainedOutput = false
    private var stopStarted: UInt64?
    private var sentKill = false
    private var emptyObservations = 0
    private let started = DispatchTime.now().uptimeNanoseconds
    private var supervision: Task<Void, Never>?
    private var wakeup: AsyncStream<Void>.Continuation?
    private var readSource: DispatchSourceRead?
    private var readSourceSuspended = false
    private var timer: DispatchSourceTimer?

    static func launch(helper: URL, directory: URL? = nil,
                       identity: TerminalSessionIdentity,
                       columns: UInt32 = 80, rows: UInt32 = 24,
                       homeRoot: URL = NativeTerminalHome.applicationRoot,
                       startup: NativeTerminalStartupApproval? = nil,
                       shellSetup: NativeTerminalShellSetup = .isolated,
                       ssh: NativeSSHLaunch? = nil,
                       expectedRootIdentity: ProjectFileIdentity? = nil) async throws -> NativeTerminalSession {
        try Task.checkCancellation()
        guard (1...1000).contains(columns), (1...1000).contains(rows) else { throw Failure.invalidGeometry }
        // This internal helper URL must be resolved from the signed app bundle
        // when production integration is added; it is never model/config input.
        var cwd: Int32 = -1
        defer { if cwd >= 0 { close(cwd) } }
        var verifiedRoot: AgentWorkspaceRoot?
        let profile: NativeTerminalStartupProfile?
        let user: NativeTerminalUserShell?
        let shellID: UInt32
        let shellPath: String
        if ssh != nil {
            guard directory == nil, startup == nil, shellSetup == .isolated,
                  expectedRootIdentity == nil else { throw Failure.unavailable(EINVAL) }
            profile = nil; user = nil; shellID = 0; shellPath = "/usr/bin/ssh"
        } else {
            guard let directory else { throw Failure.invalidDirectory }
            if let expectedRootIdentity {
                let root = try AgentWorkspaceRoot(url: directory) // Walk every component without following links.
                guard try ProjectDescriptorIdentity.read(root.descriptor.value).fileIdentity == expectedRootIdentity else {
                    throw Failure.invalidDirectory
                }
                cwd = fcntl(root.descriptor.value, F_DUPFD_CLOEXEC, 0)
                verifiedRoot = root
            } else {
                cwd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            guard cwd >= 0 else { throw Failure.invalidDirectory }
            profile = try startup?.consume(directory: directory, descriptor: cwd, shellSetup: shellSetup)
            try profile?.validate()
            user = shellSetup == .user ? try NativeTerminalUserShell.current(reviewedShell: profile?.shell) : nil
            shellID = user == nil ? (profile?.shellID ?? UInt32(fusion_terminal_default_shell())) : 3
            shellPath = user.map { URL(fileURLWithPath: $0.executable).resolvingSymlinksInPath().path }
                ?? (shellID == 2 ? "/bin/bash" : "/bin/zsh")
        }
        var flow = try TerminalByteFlow(identity: identity)
        if let command = profile?.command, !command.isEmpty {
            try flow.appendInput(Data((command + "\n").utf8), identity: identity)
        }
        let home = try NativeTerminalHome.create(in: ssh?.lifetime.home.url ?? homeRoot)
        if Task.isCancelled {
            home.removeIfEmptyAfterSettlement()
            throw CancellationError()
        }
        var launched = fusion_terminal_launch(pid: -1, master_fd: -1, report_fd: -1)
        let error: Int32
        if ssh?.persistent != nil {
            error = 0 // The framed SSH link owns its own child.
        } else if let ssh {
            let arguments = [helper.path] + ssh.arguments
            let socket = Array((ssh.agentSocket ?? "").utf8)
            if arguments.count == 1 || arguments.contains(where: { $0.utf8.contains(0) }) || socket.count > 2048 {
                error = EINVAL
            } else {
                var argv = arguments.map { strdup($0) }
                defer { argv.forEach { free($0) } }
                if argv.allSatisfy({ $0 != nil }) {
                    argv.append(nil)
                    error = socket.withUnsafeBufferPointer { bytes in
                        fusion_terminal_spawn_ssh(helper.path, home.descriptor, columns, rows,
                                                  bytes.baseAddress, UInt32(bytes.count), &argv, &launched)
                    }
                } else { error = ENOMEM }
            }
        } else {
            if let verifiedRoot {
                do {
                    try verifiedRoot.validateIdentity() // The reviewed root must still occupy its path at spawn.
                    guard try ProjectDescriptorIdentity.read(cwd).fileIdentity == expectedRootIdentity else {
                        throw Failure.invalidDirectory
                    }
                } catch {
                    home.removeIfEmptyAfterSettlement()
                    throw Failure.invalidDirectory
                }
            }
            var userEnvironment = (user?.environment ?? []).map { strdup($0) }
            defer { userEnvironment.forEach { free($0) } }
            if userEnvironment.allSatisfy({ $0 != nil }) {
                userEnvironment.append(nil)
                let environment = profile?.environmentBytes ?? Data()
                error = withExtendedLifetime(verifiedRoot) {
                    environment.withUnsafeBytes { bytes in
                        fusion_terminal_spawn(helper.path, cwd, home.descriptor, columns, rows, shellID,
                                              bytes.bindMemory(to: UInt8.self).baseAddress, UInt32(bytes.count), &userEnvironment, &launched)
                    }
                }
            } else { error = ENOMEM }
        }
        guard error == 0 else {
            home.removeIfEmptyAfterSettlement()
            throw Failure.unavailable(error)
        }
        let owner = NativeTerminalSession(identity: identity, launch: launched, home: home, flow: flow, shellPath: shellPath, shellSetup: shellSetup, ssh: ssh, columns: columns, rows: rows)
        await owner.beginSupervision()
        // After spawn, always return the owner, including stopping/unresolved
        // owners. A cancelled caller must still adopt it into the registry.
        // Start monitoring before a cancellation can close its master FD.
        return await withTaskCancellationHandler(operation: {
            if Task.isCancelled { try? await owner.stop(identity: identity) }
            return owner
        }, onCancel: {
            Task { try? await owner.stop(identity: identity) }
        })
    }

    private init(identity: TerminalSessionIdentity, launch: fusion_terminal_launch,
                 home: NativeTerminalHome, flow: TerminalByteFlow, shellPath: String, shellSetup: NativeTerminalShellSetup,
                 ssh: NativeSSHLaunch?, columns: UInt32, rows: UInt32) {
        self.identity = identity; originalPID = launch.pid
        master = launch.master_fd; report = launch.report_fd
        sshHostID = ssh?.hostID; sshLifetime = ssh
        supportsRemoteReattach = ssh?.persistent != nil
        remote = ssh?.persistent.map { NativeSSHPTYLink(plan: $0, columns: columns, rows: rows) }
        privateHome = home.url; homeOwner = home; self.flow = flow; self.shellPath = shellPath; self.shellSetup = shellSetup
    }

    private func beginSupervision() {
        // Coalesce readiness notifications, never raw bytes, to one pending
        // wakeup. Polling a small PTY buffer every10ms capped output at340KiB/s.
        let events = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        wakeup = events.continuation
        let continuation = events.continuation
        let queue = DispatchQueue(label: "fusion.terminal.readiness.\(identity.session)", qos: .userInitiated)
        if remote == nil {
            let descriptor = master
            let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
            source.setEventHandler { continuation.yield(()) }
            // The kernel monitor must finish cancellation before its FD can be reused.
            source.setCancelHandler { close(descriptor) }
            readSource = source
            source.activate()
        } else {
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self] path in
                if path.status == .satisfied { Task { await self?.reconnect(immediate: true) } }
            }
            self.monitor = monitor
            monitor.start(queue: queue)
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { continuation.yield(()) }
        timer.schedule(deadline: .now(), repeating: .milliseconds(remote == nil ? 100 : 16), leeway: .milliseconds(remote == nil ? 10 : 5))
        self.timer = timer
        timer.activate()
        // This task intentionally retains the owner while cleanup is unresolved.
        // Dropping a view/caller cannot drop an unreaped PID or close a reused FD.
        supervision = Task { [self] in
            for await _ in events.stream {
                if !tick() { break }
                updateReadSource()
            }
            self.timer?.cancel(); self.timer = nil
            self.monitor?.cancel(); self.monitor = nil
            wakeup?.finish(); wakeup = nil
            supervision = nil
        }
    }

    private func updateReadSource() {
        guard let source = readSource else { return }
        let pause = flow.isOutputPaused || outputEnded
        if pause && !readSourceSuspended { source.suspend(); readSourceSuspended = true }
        else if !pause && readSourceSuspended { source.resume(); readSourceSuspended = false }
    }

    func snapshot() -> Snapshot {
        .init(identity: identity, state: state, pendingInputBytes: flow.pendingInputBytes,
              pendingOutputBytes: flow.pendingOutputBytes, outputPaused: flow.isOutputPaused,
              inputFrozen: flow.isInputFrozen, inputHoldAttemptID: inputHoldAttemptID,
              exitStatus: exitStatus, failure: failure, stoppedByUser: stoppedByUser,
              stopClosedUndrainedOutput: stoppedWithUndrainedOutput, homeDisposition: homeDisposition,
              remoteStatus: remote?.presentation, remoteGap: remote?.gap ?? false,
              remoteCanReconnect: remote?.canReconnect ?? false)
    }

    private final class ProgramNames {
        var names = Set<String>()
        var count = 0
        var unreadable = false
    }

    /// The original child must still be witnessed and unreaped. Names are
    /// presentation only and are never used to signal or settle a process.
    func survivingProgramNames() -> (names: Set<String>, unreadable: Bool) {
        if remote != nil { return ([], state != .exited) }
        guard state == .cleanupIncomplete || state == .stopping else { return ([], state != .exited) }
        return observedProgramNames()
    }

    func runningCommandNames() -> Set<String> {
        guard remote == nil, state == .running else { return [] }
        return observedProgramNames().names
    }

    private func observedProgramNames() -> (names: Set<String>, unreadable: Bool) {
        guard !reaped, fusion_terminal_observe(originalPID) >= 0 else { return ([], state != .exited) }
        let programs = ProgramNames()
        let count = fusion_terminal_member_names(originalPID, { context, value in
            guard let context else { return }
            let programs = Unmanaged<ProgramNames>.fromOpaque(context).takeUnretainedValue()
            programs.count += 1
            guard let value, let name = String(validatingCString: value), !name.isEmpty,
                  !name.contains("/"), !name.contains("\\"),
                  !name.unicodeScalars.contains(where: {
                      switch $0.properties.generalCategory {
                      case .control, .format, .lineSeparator, .paragraphSeparator: true
                      default: false
                      }
                  }) else { programs.unreadable = true; return }
            programs.names.insert(name)
        }, Unmanaged.passUnretained(programs).toOpaque())
        return (programs.names, programs.unreadable || count < 0 || programs.count != Int(count))
    }

    func write(_ bytes: Data, identity: TerminalSessionIdentity) throws {
        try requireIdentity(identity)
        guard state == .running else { throw Failure.inputClosed }
        guard inputHoldAttemptID == nil else { throw Failure.inputHeld }
        if remote != nil {
            guard !flow.isInputFrozen else { throw TerminalByteFlow.Rejection.inputFrozen }
            try remote?.sendInput(bytes)
            return
        }
        try flow.appendInput(bytes, identity: identity)
        wakeup?.yield(())
    }

    func resize(columns: UInt32, rows: UInt32, identity: TerminalSessionIdentity) throws {
        try requireIdentity(identity)
        guard (1...1000).contains(columns), (1...1000).contains(rows) else { throw Failure.invalidGeometry }
        guard state == .running, remote != nil || master >= 0 else { throw Failure.inputClosed }
        if remote != nil { try remote?.resize(columns, rows); return }
        guard fusion_terminal_resize(master, columns, rows) == 0 else { throw Failure.unavailable(errno) }
    }

    func interrupt(identity: TerminalSessionIdentity) throws {
        try requireIdentity(identity)
        if remote != nil { try write(Data([3]), identity: identity); return }
        guard state == .running, master >= 0 else { throw Failure.inputClosed }
        guard inputHoldAttemptID == nil else { throw Failure.inputHeld }
        var character: UInt8 = 0
        if fusion_terminal_interrupt_character(master, &character) != 0 {
            guard sshHostID != nil, errno == ENOTSUP else { throw Failure.unavailable(errno) }
            // Interactive SSH puts the local tty in raw mode and forwards Ctrl-C.
            character = 3
        }
        // Preserve input ordering and the same bounded/held admission as typing.
        try write(Data([character]), identity: identity)
    }

    func peekOutput(identity: TerminalSessionIdentity) throws -> TerminalByteFlow.OutputBatch? {
        try requireIdentity(identity)
        return try flow.peekOutput(identity: identity)
    }

    func acknowledgeOutput(identity: TerminalSessionIdentity, sequence: UInt64) throws {
        try requireIdentity(identity)
        try flow.acknowledgeOutput(identity: identity, sequence: sequence)
        updateReadSource(); wakeup?.yield(())
    }

    func stop(identity: TerminalSessionIdentity, requestedByUser: Bool = false, detachPersistent: Bool = false) throws {
        try requireIdentity(identity)
        guard state != .exited, state != .ownershipUnknown else { return }
        if remote != nil {
            freezeInput()
            state = .stopping
            stoppedByUser = requestedByUser
            remote?.startClosing(detach: detachPersistent)
        } else {
            beginStop(reason: nil, closeTerminal: true, requestedByUser: requestedByUser)
        }
        wakeup?.yield(())
    }

    /// Reversible close-review hold. Returning from this actor operation is the
    /// input barrier: an earlier synchronous flush has finished, and neither new
    /// input nor queued bytes can reach the PTY until this exact hold is released.
    /// Output and process supervision continue. Settled/unresolved owners are
    /// separate registry participants and cannot acquire a new input hold.
    func holdInput(identity: TerminalSessionIdentity, attemptID: UUID) throws {
        try requireIdentity(identity)
        guard state == .starting || state == .running, !flow.isInputFrozen else {
            throw Failure.inputClosed
        }
        if let held = inputHoldAttemptID {
            guard held == attemptID else { throw Failure.inputHoldMismatch }
            return
        }
        inputHoldAttemptID = attemptID
    }

    /// Removes only this attempt's hold. It does not change lifecycle state or
    /// thaw irreversible byte-flow freeze; stale/consumed callbacks fail closed.
    func releaseInputHold(identity: TerminalSessionIdentity, attemptID: UUID) throws {
        try requireInputHold(identity: identity, attemptID: attemptID)
        inputHoldAttemptID = nil
        if state == .running, !flow.isInputFrozen { wakeup?.yield(()) }
    }

    /// The caller must first finish the global hold/approval barrier. Commit is
    /// irreversible: queued input is discarded and the original owner is stopped.
    func commitInputHoldForStop(identity: TerminalSessionIdentity, attemptID: UUID, detachPersistent: Bool = false) throws {
        try requireInputHold(identity: identity, attemptID: attemptID)
        try stop(identity: identity, detachPersistent: detachPersistent)
    }

    private func requireInputHold(identity: TerminalSessionIdentity, attemptID: UUID) throws {
        try requireIdentity(identity)
        guard inputHoldAttemptID == attemptID else { throw Failure.inputHoldMismatch }
    }

    /// Called only after close approval, for every affected owner before any
    /// owner is drained. Cancelling a close happens before this irreversible step.
    func freezeForClose(identity: TerminalSessionIdentity) throws {
        try requireIdentity(identity)
        freezeInput()
    }

    private func requireIdentity(_ candidate: TerminalSessionIdentity) throws {
        guard candidate == identity else { throw Failure.staleSession }
    }

    private func freezeInput() {
        // Direct Stop, lifecycle failure and committed close supersede any
        // reversible hold. A late release can never restore input admission.
        inputHoldAttemptID = nil
        try? flow.freezeInput(identity: identity)
    }

    private func closeMaster() {
        guard master >= 0 else { return }
        if let source = readSource {
            source.cancel()
            if readSourceSuspended { source.resume(); readSourceSuspended = false }
            readSource = nil
        } else { close(master) }
        master = -1
    }

    private func closeReport() {
        guard report >= 0 else { return }
        close(report); report = -1
    }

    private func markUnknown() {
        state = .ownershipUnknown; failure = "Original terminal process ownership could not be confirmed."
        freezeInput(); closeMaster(); closeReport()
        // Sticky quarantine. No numeric signalling or reaping after lost identity.
    }

    private func observe() -> Int32 {
        guard !reaped, state != .ownershipUnknown else { return -ECHILD }
        let observed = fusion_terminal_observe(originalPID)
        if observed < 0, observed != -EINTR { markUnknown() }
        return observed
    }

    @discardableResult private func signalOriginal(_ signal: Int32) -> Bool {
        // Exact direct-child identity is retained by WNOWAIT. No other service
        // may waitpid this child; unexpected external reaping quarantines it.
        guard observe() == 0 else { return false }
        if kill(originalPID, signal) == 0 { return true }
        if errno != ESRCH { failure = "Terminal signal could not be delivered." }
        return false
    }

    private func beginStop(reason: String?, closeTerminal: Bool, requestedByUser: Bool = false) {
        if let reason { failure = failure ?? reason }
        freezeInput()
        let startingStop = stopStarted == nil
        if startingStop {
            stopStarted = DispatchTime.now().uptimeNanoseconds
            state = .stopping
        }
        if closeTerminal, master >= 0 {
            let signalled = signalOriginal(SIGHUP)
            if startingStop, requestedByUser, sshHostID != nil, signalled { stoppedByUser = true }
            // Kernel terminal hangup targets foreground ownership. Do not cache
            // and signal numeric descendant PIDs or process groups.
            stoppedWithUndrainedOutput = !outputEnded
            closeMaster(); outputEnded = true
        }
    }

    private func readLaunchReport() {
        guard report >= 0 else { return }
        var bytes = [UInt8](repeating: 0, count: 32)
        for _ in 0..<4 {
            let count = Darwin.read(report, &bytes, bytes.count)
            if count > 0 {
                guard reportBytes.count + count <= 16 else {
                    closeReport(); beginStop(reason: "Invalid terminal launch report.", closeTerminal: true); return
                }
                reportBytes.append(contentsOf: bytes.prefix(count))
            } else if count == 0 {
                closeReport(); reportEnded = true; return
            } else if errno == EINTR { continue }
            else if errno == EAGAIN || errno == EWOULDBLOCK { return }
            else { closeReport(); beginStop(reason: "Terminal launch report was interrupted.", closeTerminal: true); return }
        }
    }

    private func readOutput() {
        guard master >= 0, !outputEnded, !flow.isOutputPaused else { return }
        // Drain a bounded burst with a separate CPU-time budget, then yield.
        // Readiness wakes the owner again when the producer refills the PTY.
        let deadline = DispatchTime.now().uptimeNanoseconds + 2_000_000
        for _ in 0..<64 {
            guard DispatchTime.now().uptimeNanoseconds < deadline else { return }
            let available = min(16_384, flow.remainingOutputCapacityBytes)
            guard available > 0, !flow.isOutputPaused else { return }
            var bytes = [UInt8](repeating: 0, count: available)
            let count = Darwin.read(master, &bytes, bytes.count)
            if count > 0 {
                do { try flow.appendOutput(Data(bytes.prefix(count)), identity: identity) }
                catch { beginStop(reason: "Terminal output admission failed.", closeTerminal: true); return }
            } else if count == 0 || (count < 0 && errno == EIO) { outputEnded = true; return }
            else if errno == EINTR { continue }
            else if errno == EAGAIN || errno == EWOULDBLOCK { return }
            else { beginStop(reason: "Terminal output could not be read.", closeTerminal: true); return }
        }
    }

    private func flushInput() {
        guard state == .running, master >= 0, !flow.isInputFrozen, inputHoldAttemptID == nil else { return }
        do {
            for _ in 0..<4 {
                guard let bytes = try flow.peekInput(maximumBytes: 16_384, identity: identity) else { return }
                let count = bytes.withUnsafeBytes { Darwin.write(master, $0.baseAddress, $0.count) }
                if count > 0 { try flow.consumeInput(writtenBytes: count, identity: identity) }
                else if count < 0 && errno == EINTR { continue }
                else if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) { return }
                else { beginStop(reason: "Terminal input could not be written.", closeTerminal: true); return }
            }
        } catch { beginStop(reason: "Terminal input admission failed.", closeTerminal: true) }
    }

    func reconnect(immediate: Bool = false) {
        remote?.retry(immediate: immediate)
        wakeup?.yield(())
    }

    private func tickRemote() -> Bool {
        guard state != .exited else { return false }
        if remote?.ownershipIsUnknown == true {
            state = .ownershipUnknown
            return true
        }
        do {
            for _ in 0..<8 {
                guard let data = try remote?.tick(admitsOutput:
                    !flow.isOutputPaused && flow.remainingOutputCapacityBytes >= 32_768) else { break }
                if !data.isEmpty { try flow.appendOutput(data, identity: identity) }
            }
            if remote?.isSettled == true {
                freezeInput()
                state = .exited
                homeDisposition = homeOwner.removeIfEmptyAfterSettlement()
                sshLifetime = nil
                return false
            }
            if state == .starting, remote?.presentation != .connecting { state = .running }
        } catch {
            failure = error is NativeSSHPTYCursor.Failure ? error.localizedDescription
                : "The remote terminal operation could not be confirmed."
            if state == .stopping || state == .cleanupIncomplete {
                state = .cleanupIncomplete
                remote?.suspendClose()
            }
        }
        return true
    }

    private func tick() -> Bool {
        if remote != nil { return tickRemote() }
        if state == .exited { return false }
        if state == .ownershipUnknown { return true }
        if flow.isOutputSequenceExhausted {
            beginStop(reason: "Terminal output sequence was exhausted.", closeTerminal: true)
        }
        readLaunchReport()
        readOutput()
        let observed = observe()
        if state == .ownershipUnknown { return true }
        let now = DispatchTime.now().uptimeNanoseconds
        if state == .starting {
            // A pre-exec report followed by EOF alone is not exec evidence. The
            // retained original child must also be live as the exact selected executable.
            if reportEnded {
                if reportBytes != Data(repeating: 0, count: 8) {
                    beginStop(reason: sshHostID == nil ? "Terminal shell could not start." : "SSH could not start.", closeTerminal: true)
                } else if observed == 0, fusion_terminal_is_shell(originalPID, shellPath) == 1 {
                    state = .running
                }
            }
            if now - started >= 5_000_000_000 {
                beginStop(reason: sshHostID == nil ? "Terminal shell startup timed out." : "SSH startup timed out.", closeTerminal: true)
            }
            if observed == 1 {
                let reason = sshHostID == nil ? "Terminal shell exited before startup completed." : nil
                beginStop(reason: reason, closeTerminal: false)
            }
        }
        flushInput()
        if observed == 1, stopStarted == nil { beginStop(reason: nil, closeTerminal: false) }
        if outputEnded, observed == 0, stopStarted == nil { beginStop(reason: nil, closeTerminal: true) }
        if let stopStarted {
            if now >= stopStarted, now - stopStarted >= 500_000_000, !sentKill, observed == 0 {
                sentKill = true; signalOriginal(SIGKILL)
            }
            if state == .ownershipUnknown { return true }
            if observed == 1 {
                let members = fusion_terminal_members(originalPID)
                emptyObservations = members == 0 ? emptyObservations + 1 : 0
                if members < 0 { state = .cleanupIncomplete }
                if emptyObservations >= 2, outputEnded {
                    var status: Int32 = 0
                    let pid = waitpid(originalPID, &status, WNOHANG)
                    if pid == originalPID {
                        reaped = true; exitStatus = status; state = .exited
                        homeDisposition = homeOwner.removeIfEmptyAfterSettlement()
                        sshLifetime = nil
                        closeMaster(); closeReport()
                        return false
                    }
                    if pid < 0, errno != EINTR { markUnknown(); return true }
                }
            }
            if now >= stopStarted, now - stopStarted >= 2_000_000_000 { state = .cleanupIncomplete }
        }
        return true
    }
}
