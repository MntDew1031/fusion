import Darwin
import Foundation

/// Owns one process group, retaining its unreaped leader until no live group
/// member remains. Numeric process-group IDs are never signalled after reap.
enum NativeAgentCommandWorker {
    static let outputLimit = 65_536

    static func run(_ prepared: NativeAgentPreparedCommand, grantID: String,
                    authorization: NativeWorkspacePublicationFence,
                    cancellation: NativeAgentCommandCancellation,
                    probe: NativeAgentCommandWriteProbe? = nil, reportProjectChanges: Bool = false,
                    onOutput: @escaping @Sendable (String) -> Void) -> NativeAgentCommandReceipt {
        // One monotonic budget covers admission, inspection and execution.
        // Group cleanup retains its five-second grace. Direct Node adds a separate
        // bounded five-second identity postcheck before publishing its receipt.
        let readOnlyProbe = probe == .allWrites
        let start = DispatchTime.now().uptimeNanoseconds
        let deadline = start + UInt64(prepared.review.timeoutSeconds) * 1_000_000_000
        var scratch: URL?
        var gitStage: NativeAgentGitInitStaging?
        var retainedForCleanup = false
        defer {
            if !retainedForCleanup, let scratch { try? FileManager.default.removeItem(at: scratch) }
        }
        do {
            guard !cancellation.isCancelled, authorization.authorize(grantID: grantID) else {
                return .notLaunched("Command access was cancelled or revoked.")
            }
            try prepared.validate()
            try prepared.validateRestrictedBoundary()
            if prepared.review.networkRequest != nil {
                guard probe == nil else { throw NativeAgentCommandFailure.invalidRequest }
                return try NativeAgentCommandHTTPWorker.run(prepared, grantID: grantID, authorization: authorization,
                    cancellation: cancellation, deadline: deadline, onOutput: onOutput)
            }
            let isFullAccess = prepared.nodeAdmission == nil && prepared.verificationProtectedRoots == nil && prepared.isFullAccess
            let hasShellNetwork = prepared.review.shellNetwork != nil
            if probe != nil {
                guard !isFullAccess, !hasShellNetwork, prepared.protectGitControls,
                      prepared.verificationProtectedRoots == nil,
                      !prepared.review.initializesGitRepository, prepared.review.gitCommitMessage == nil else {
                    throw NativeAgentCommandFailure.invalidRequest
                }
            }
            guard !hasShellNetwork || (prepared.protectGitControls && prepared.restrictedWriteRoots != nil &&
                prepared.nodeAdmission == nil && prepared.verificationProtectedRoots == nil && !isFullAccess) else {
                throw NativeAgentCommandFailure.networkNotAvailable
            }
            if !isFullAccess {
                guard FileManager.default.isExecutableFile(atPath: "/usr/bin/sandbox-exec") else {
                    throw NativeAgentCommandFailure.unavailable
                }
            }
            var template = Array("/private/tmp/fusion-command-XXXXXXXX".utf8CString)
            guard let made = mkdtemp(&template) else { throw NativeAgentCommandFailure.unavailable }
            let temporary = URL(fileURLWithPath: String(cString: made), isDirectory: true)
            scratch = temporary
            let writeMonitor = try probe.map { try NativeAgentCommandWriteMonitor(scratch: temporary, probe: $0) }
            if prepared.review.initializesGitRepository {
                try NativeAgentGitInitStaging.requireAbsent(root: prepared.root)
                gitStage = try NativeAgentGitInitStaging(root: prepared.root, authorization: authorization, grantID: grantID)
                try FileManager.default.createDirectory(at: temporary.appendingPathComponent("empty-git-template"),
                    withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            }
            let profile: URL?
            var readOnlyPolicy: String?
            if !isFullAccess {
                if prepared.nodeAdmission == nil && gitStage == nil {
                    try NativeAgentCommandSandbox.prepareTools(scratch: temporary)
                }
                let profileURL = temporary.appendingPathComponent("sandbox.sb")
                let policy = try (gitStage != nil ? NativeAgentCommandSandbox.gitInitProfile : nil)
                    ?? prepared.nodeAdmission.map { try NativeAgentCommandSandbox.nodeProfile(imageCount: $0.imagePaths.count) }
                    ?? prepared.verificationProtectedRoots.map { NativeAgentCommandSandbox.verificationProfile(protectedRootCount: $0.count) }
                    ?? (hasShellNetwork ? NativeAgentCommandSandbox.networkProjectProfile :
                        prepared.protectGitControls ? NativeAgentCommandSandbox.projectProfile : NativeAgentCommandSandbox.profile)
                let protectedPolicy = gitStage == nil ? policy
                    + NativeAgentCommandSandbox.restrictedWriteDenials(count: prepared.restrictedWriteRoots?.count ?? 0)
                    + NativeAgentCommandSandbox.recoveryDenials(rootCount: prepared.recoveryDeniedPaths.count,
                        ancestorCount: prepared.recoveryAncestorPaths.count) : policy
                if let writeMonitor {
                    // Pass the probe policy directly to
                    // Seatbelt. The model's writable scratch holds no copy.
                    readOnlyPolicy = protectedPolicy + "\n" + writeMonitor.denialRule
                    profile = nil
                } else {
                    try Data(protectedPolicy.utf8).write(to: profileURL, options: .withoutOverwriting)
                    profile = profileURL
                }
            } else {
                profile = nil
            }

            var descriptors: [Int32] = [-1, -1]
            guard pipe(&descriptors) == 0 else { throw NativeAgentCommandFailure.unavailable }
            let readDescriptor = descriptors[0]
            var writeDescriptor = descriptors[1]
            defer { close(readDescriptor); if writeDescriptor >= 0 { close(writeDescriptor) } }
            guard fcntl(readDescriptor, F_SETFD, FD_CLOEXEC) == 0,
                  fcntl(writeDescriptor, F_SETFD, FD_CLOEXEC) == 0,
                  fcntl(readDescriptor, F_SETFL, O_NONBLOCK) == 0 else { throw NativeAgentCommandFailure.unavailable }
            if !isFullAccess {
                try validateTree(prepared, deadline: deadline, cancellation: cancellation)
            }
            if let node = prepared.nodeAdmission {
                try node.revalidate(deadline: min(deadline, DispatchTime.now().uptimeNanoseconds + 5_000_000_000),
                                    cancelled: { cancellation.isCancelled })
            }
            if isFullAccess {
                // Earlier builds may have left journals before their Git
                // excludes existed. Backfill before the sandboxed child sees them.
                try? prepared.root.installGitRecoveryExcludes(onlyIfRecoveryExists: true) {
                    !cancellation.isCancelled && authorization.authorize(grantID: grantID)
                }
            }
            try prepared.validate()
            try prepared.validateRestrictedBoundary()
            if let writeMonitor, !writeMonitor.confirmReports(beforeLaunch: true, deadline: deadline,
                cancelled: { cancellation.isCancelled || !authorization.authorize(grantID: grantID) }) {
                return .notLaunched("Fusion could not verify the command safety check.")
            }
            let previousFiles = (reportProjectChanges && !readOnlyProbe && gitStage == nil)
                ? try? NativeAgentCommandChangeSummary.observe(prepared, deadline: deadline,
                    cancelled: { cancellation.isCancelled }) : nil
            let process = try spawn(prepared: prepared, profile: profile, readOnlyPolicy: readOnlyPolicy,
                                    scratch: temporary, gitStage: gitStage,
                                    output: writeDescriptor, authorization: authorization,
                                    grantID: grantID, deadline: deadline, cancellation: cancellation)
            close(writeDescriptor)
            writeDescriptor = -1

            var captured = Data()
            var truncated = false, timedOut = false, cancelled = false, changed = false
            var reason: String?
            var runtimeUnverified = false
            var leader: siginfo_t?
            var leaderUnavailable = false
            var eof = false
            var stopAt: UInt64?
            var killSent = false
            var nextValidation = start
            var lastOutput = Data()
            var lastOutputTime = start

            while true {
                let now = DispatchTime.now().uptimeNanoseconds
                if let writeMonitor {
                    writeMonitor.poll()
                    if writeMonitor.deniedProjectWrite { reason = reason ?? "cancelled" }
                    if !writeMonitor.canObserve { reason = reason ?? "supervisionFailed" }
                }
                var buffer = [UInt8](repeating: 0, count: 4096)
                // A producer cannot monopolize this loop or postpone timeout.
                for _ in 0..<32 {
                    let count = read(readDescriptor, &buffer, buffer.count)
                    if count > 0 {
                        let remaining = max(0, outputLimit - captured.count)
                        captured.append(contentsOf: buffer.prefix(min(count, remaining)))
                        if count > remaining { truncated = true; reason = reason ?? "outputLimit" }
                    } else if count == 0 { eof = true; break }
                    else if errno == EINTR { continue }
                    else if errno == EAGAIN || errno == EWOULDBLOCK { break }
                    else { reason = reason ?? "supervisionFailed"; break }
                }
                if gitStage == nil, now - lastOutputTime >= 50_000_000, captured != lastOutput {
                    onOutput(String(decoding: captured, as: UTF8.self))
                    lastOutput = captured; lastOutputTime = now
                }
                if cancellation.isCancelled || !authorization.authorize(grantID: grantID) {
                    cancelled = true; reason = reason ?? "cancelled"
                }
                if now >= deadline, leader == nil { timedOut = true; reason = reason ?? "timedOut" }
                if now >= nextValidation {
                    do { try prepared.validate(); try prepared.validateRestrictedBoundary() }
                    catch { changed = true; reason = reason ?? "workspaceChanged" }
                    if reason == nil {
                        do { try prepared.nodeAdmission?.validateMetadata(deadline: deadline, cancelled: { cancellation.isCancelled }) }
                        catch { runtimeUnverified = true; reason = "supervisionFailed" }
                    }
                    nextValidation = now + 100_000_000
                }
                if leader == nil, !leaderUnavailable {
                    var info = siginfo_t()
                    let result = waitid(P_PID, id_t(process), &info, WEXITED | WNOHANG | WNOWAIT)
                    if result == 0, info.si_pid == process { leader = info }
                    else if result < 0, errno != EINTR {
                        // Unexpected external reaping loses process-group
                        // ownership. Never risk signalling a reused PGID.
                        leaderUnavailable = true; reason = "supervisionFailed"
                    }
                }
                if leaderUnavailable { break }
                if stopAt == nil, reason != nil || leader != nil {
                    stopAt = now
                    kill(-process, SIGTERM)
                }
                if let stopAt, now - stopAt >= 200_000_000, !killSent {
                    kill(-process, SIGKILL); killSent = true
                }
                if killSent, leader != nil, eof, (try? hasLiveMembers(group: process, exitedLeader: process)) == false { break }
                if let stopAt, now - stopAt >= 5_000_000_000 { reason = "cleanupIncomplete"; break }
                var event = pollfd(fd: readDescriptor, events: Int16(POLLIN), revents: 0)
                if eof { usleep(10_000) } else { _ = poll(&event, 1, 10) }
            }

            let cleanupIncomplete = leaderUnavailable || leader == nil || (try? hasLiveMembers(group: process, exitedLeader: process)) != false
            if cleanupIncomplete, let gitStage { cancellation.retainUnsettledGitStage(gitStage) }
            if leaderUnavailable { retainedForCleanup = true; cancellation.markSettled(false) }
            if cleanupIncomplete, !leaderUnavailable {
                // Retain root, cwd and PID ownership in a background reaper.
                // The receipt requires native UI to retain its editing hold.
                retainedForCleanup = true
                DispatchQueue.global(qos: .utility).async {
                    finishCleanup(process: process, prepared: prepared, scratch: temporary, cancellation: cancellation)
                }
            } else if !leaderUnavailable {
                var status: Int32 = 0
                while waitpid(process, &status, 0) < 0 && errno == EINTR { }
                if prepared.nodeAdmission == nil && gitStage == nil { cancellation.markSettled(true) }
            }
            if let node = prepared.nodeAdmission, !cleanupIncomplete {
                // Keep editor/host ownership until final validation completes. A
                // cancelled or exhausted verification cannot certify success.
                do {
                    try node.revalidate(deadline: DispatchTime.now().uptimeNanoseconds + 5_000_000_000,
                                        cancelled: { cancellation.isCancelled })
                } catch { runtimeUnverified = true }
                cancellation.markSettled(true)
            }
            do { try prepared.validate() } catch { changed = true; reason = reason ?? "workspaceChanged" }
            var verifiedProbeDenial = false
            if let writeMonitor, !cleanupIncomplete, !cancelled, !timedOut, !changed,
               authorization.authorize(grantID: grantID) {
                if !writeMonitor.deniedProjectWrite {
                    let reportDeadline = DispatchTime.now().uptimeNanoseconds + 1_300_000_000
                    if !writeMonitor.confirmReports(beforeLaunch: false, deadline: reportDeadline,
                        cancelled: { cancellation.isCancelled || !authorization.authorize(grantID: grantID) }) {
                        reason = "supervisionFailed"
                    }
                }
                verifiedProbeDenial = writeMonitor.deniedProjectWrite && !cancellation.isCancelled
                    && authorization.authorize(grantID: grantID)
            }
            let changes: NativeAgentCommandChangeSummary?
            if readOnlyProbe, !cleanupIncomplete, !changed {
                changes = NativeAgentCommandChangeSummary.none
            } else if let previousFiles, !cleanupIncomplete, !changed,
                      let currentFiles = try? NativeAgentCommandChangeSummary.observe(prepared,
                        deadline: DispatchTime.now().uptimeNanoseconds + 300_000_000, cancelled: { false }) {
                changes = currentFiles.changes(since: previousFiles)
            } else { changes = nil }
            // At most 64 KiB has been retained, even if a child emitted more.
            if gitStage == nil, captured != lastOutput { onOutput(String(decoding: captured, as: UTF8.self)) }
            let exitCode = leader.flatMap { $0.si_code == CLD_EXITED ? Int($0.si_status) : nil }
            let signal = leader.flatMap { $0.si_code != CLD_EXITED ? Int($0.si_status) : nil }
            var gitMessage: String?
            if let gitStage, !cleanupIncomplete {
                if exitCode == 0, reason == nil, !cancelled, !timedOut {
                    do {
                        guard let tool = prepared.gitInitTool else { throw NativeAgentCommandFailure.unavailable }
                        try tool.revalidate()
                        try gitStage.publish(prepared: prepared, grantID: grantID,
                            authorization: authorization, cancellation: cancellation)
                        gitMessage = "Git repository initialized after exact command review."
                    } catch {
                        changed = true; reason = "publicationFailed"
                        gitMessage = error is NativeAgentGitInitStaging.PublicationFailure
                            ? "Git initialization may already be published, but final verification failed. Check Git Changes before any retry."
                            : "Git initialization could not be published safely. Private staging was retained for inspection; do not retry automatically."
                    }
                } else {
                    gitMessage = "Git initialization did not publish. Private staging was retained for inspection; do not retry automatically."
                }
                cancellation.markSettled(true)
            }
            let status = cleanupIncomplete ? "cleanupIncomplete" :
                (runtimeUnverified ? "supervisionFailed" : (verifiedProbeDenial ? "cancelled" : (reason ?? "completed")))
            let runtimeDetail = prepared.nodeAdmission.map { " " + $0.summary + " "
                + (runtimeUnverified || cleanupIncomplete ? "Runtime identity verification is incomplete or changed; the result is unverified. Effects may have occurred." : "Runtime identity checks matched; this is not immutable execution attestation.") } ?? ""
            let finishedMessage = readOnlyProbe
                ? "Offline command checked with project writes blocked."
                : probe == .deletion
                ? "Offline command checked with project file removal blocked."
                : isFullAccess
                ? "Full access command finished as your Mac account; Fusion recovery data and Docker broker paths remained protected." + runtimeDetail
                : hasShellNetwork
                    ? "The sandboxed command finished with outbound networking for this run. Workspace files may have changed."
                    : "Strict offline command finished; workspace files may have changed. Some tools requiring posix_spawn, new process groups, network access, or personal configuration are unsupported." + runtimeDetail
            let dispositionMessage = gitMessage ?? (cleanupIncomplete
                ? "Process cleanup could not be confirmed. Keep this workspace closed to editing and inspect the native command status. Files may have changed." + runtimeDetail
                : finishedMessage)
            let commandLabel = String(decoding: prepared.review.command.utf8.prefix(1_000), as: UTF8.self)
            return .init(status: status, output: gitStage == nil ? String(decoding: captured, as: UTF8.self) :
                            (gitMessage == "Git repository initialized after exact command review." ? "Git repository initialized.\n" : ""),
                         exitCode: exitCode, terminationSignal: signal, truncated: truncated,
                         timedOut: timedOut, cancelled: cancelled || verifiedProbeDenial, launched: true,
                         cleanupIncomplete: cleanupIncomplete, workspaceChanged: changed,
                         message: reportProjectChanges
                            ? "\(commandLabel) — \(changes?.label ?? "Project file changes could not be verified"). " + dispositionMessage
                            : dispositionMessage,
                         capabilityLimits: isFullAccess ? nil : hasShellNetwork
                             ? NativeAgentCommandReceipt.networkSandboxLimits : NativeAgentCommandReceipt.strictSandboxLimits,
                         readOnlyWriteDenied: verifiedProbeDenial, verifiedChangeSummary: changes?.label)
        } catch {
            let stageNote = gitStage.map { _ in " Private Git staging was not published; inspect it before retrying." } ?? ""
            return .notLaunched(((error as? LocalizedError)?.errorDescription ??
                "The working directory or strict command sandbox is unavailable.") + stageNote)
        }
    }

    /// Seatbelt resolves symlinks, but a pre-existing hard link is another
    /// pathname to the same inode. Reject it before granting a command any
    /// execution time. The profile also denies creating new hard links.
    private static func validateTree(_ prepared: NativeAgentPreparedCommand, deadline: UInt64,
                                     cancellation: NativeAgentCommandCancellation) throws {
        let scanDeadline = min(deadline, DispatchTime.now().uptimeNanoseconds + 5_000_000_000)
        var paths = [(".", 0)]
        var count = 0
        while let (path, depth) = paths.popLast() {
            guard !cancellation.isCancelled else { throw NativeAgentCommandFailure.inactive }
            guard DispatchTime.now().uptimeNanoseconds < deadline else { throw NativeAgentCommandFailure.admissionTimedOut }
            guard depth <= 64, DispatchTime.now().uptimeNanoseconds < scanDeadline else { throw NativeAgentCommandFailure.unsafeTree }
            // Recovery namespaces are inaccessible to the child. Do not read
            // their contents as a side effect of granting command access.
            let entries = try prepared.root.entries(path: path)
            count += entries.count
            guard count <= 50_000 else { throw NativeAgentCommandFailure.unsafeTree }
            for entry in entries {
                guard DispatchTime.now().uptimeNanoseconds < deadline else { throw NativeAgentCommandFailure.admissionTimedOut }
                guard !cancellation.isCancelled, DispatchTime.now().uptimeNanoseconds < scanDeadline else {
                    throw NativeAgentCommandFailure.unsafeTree
                }
                // A linked worktree's .git file can redirect writes to an
                // arbitrary gitdir under a different name inside the project.
                if prepared.verificationProtectedRoots != nil,
                   entry.name.lowercased() == ".git", entry.kind != "directory" {
                    throw NativeAgentCommandFailure.linkedGitdir
                }
                if prepared.protectGitControls, entry.name.lowercased() == ".git", entry.kind != "directory",
                   !usesOutsideGitDirectory(entry, root: prepared.root) {
                    throw NativeAgentCommandFailure.unsafeGitControls
                }
                if prepared.protectGitControls, entry.kind == "symbolicLink",
                   [".git", ".agents", ".codex", ".aws"].contains(entry.name.lowercased()) {
                    throw NativeAgentCommandFailure.unsafeGitControls
                }
                if prepared.protectGitControls, entry.name.lowercased() == ".git", entry.kind == "directory" {
                    try validateNestedGitBoundary(entry, prepared: prepared)
                }
                switch entry.kind {
                case "directory": paths.append((entry.path, depth + 1))
                case "file":
                    let (file, _) = try prepared.root.open(path: entry.path, directory: false)
                    guard try file.metadata().links == 1 else { throw NativeAgentCommandFailure.unsafeTree }
                case "symbolicLink": break // Never follow links during inspection.
                default: throw NativeAgentCommandFailure.unsafeTree
                }
            }
        }
        try prepared.validate()
    }

    /// A nested Git directory can name a shared administrative directory with
    /// an ordinary filename. Refuse any such destination not already included
    /// in the immutable profile. The child cannot add or retarget `.git` or its
    /// commondir file because all namespace writes are denied by Seatbelt.
    private static func validateNestedGitBoundary(_ entry: AgentWorkspaceEntry, prepared: NativeAgentPreparedCommand) throws {
        guard let policy = prepared.protectedPathPolicy, let denied = prepared.restrictedWriteRoots else {
            throw NativeAgentCommandFailure.unsafeGitControls
        }
        // The shared Git pointer reader uses Git's canonical `.git` spelling.
        // On a case-sensitive volume, fail closed for an alternate spelling
        // with a redirect rather than assuming that reader inspected it.
        if entry.name != ".git", try prepared.root.entries(path: entry.path).contains(where: { $0.name.lowercased() == "commondir" }) {
            throw NativeAgentCommandFailure.unsafeGitControls
        }
        let nested = prepared.root.url.appendingPathComponent(entry.path).deletingLastPathComponent()
        for target in try policy.restrictedWritePaths(projectRoot: nested) {
            if target.pathComponents.contains(where: { NativeAgentProtectedPaths.restrictedWriteComponents.contains($0.lowercased()) }) { continue }
            guard denied.contains(where: { target.path == $0.path || target.path.hasPrefix($0.path + "/") }) else {
                throw NativeAgentCommandFailure.unsafeGitControls
            }
        }
    }

    /// A normal linked worktree can point to Git data outside the workspace.
    /// That target remains outside the sandbox's write grant.
    private static func usesOutsideGitDirectory(_ entry: AgentWorkspaceEntry, root: AgentWorkspaceRoot) -> Bool {
        guard entry.kind == "file" else { return false }
        guard let text = try? root.read(path: entry.path, maximumBytes: 4_096).text,
              text.hasPrefix("gitdir: "), text.hasSuffix("\n") else { return false }
        let target = String(text.dropFirst("gitdir: ".count).dropLast())
        guard !target.isEmpty, !target.contains(where: \.isNewline) else { return false }
        let marker = root.url.appendingPathComponent(entry.path)
        let absolute = target.hasPrefix("/") ? target : marker.deletingLastPathComponent().path + "/" + target
        guard let resolved = realpath(absolute, nil) else { return false }
        defer { free(resolved) }
        let external = String(cString: resolved)
        return external != root.url.path && !external.hasPrefix(root.url.path + "/")
    }

    private static func recoveryParameters(_ prepared: NativeAgentPreparedCommand) -> [String] {
        prepared.recoveryDeniedPaths.enumerated().flatMap { ["-D", "RECOVERY_DENY_\($0.offset)=\($0.element)"] }
            + prepared.recoveryAncestorPaths.enumerated().flatMap { ["-D", "RECOVERY_ANCESTOR_\($0.offset)=\($0.element)"] }
    }

    private static func spawn(prepared: NativeAgentPreparedCommand, profile: URL?, readOnlyPolicy: String?, scratch: URL,
                              gitStage: NativeAgentGitInitStaging?,
                              output: Int32, authorization: NativeWorkspacePublicationFence,
                              grantID: String, deadline: UInt64, cancellation: NativeAgentCommandCancellation) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw NativeAgentCommandFailure.unavailable }
        defer { posix_spawn_file_actions_destroy(&actions) }
        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else { throw NativeAgentCommandFailure.unavailable }
        defer { posix_spawnattr_destroy(&attributes) }
        var empty = sigset_t(), defaults = sigset_t()
        sigemptyset(&empty); sigfillset(&defaults)
        let flags = Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF)
        guard posix_spawnattr_setflags(&attributes, flags) == 0,
              posix_spawnattr_setpgroup(&attributes, 0) == 0,
              posix_spawnattr_setsigmask(&attributes, &empty) == 0,
              posix_spawnattr_setsigdefault(&attributes, &defaults) == 0,
              posix_spawn_file_actions_addfchdir_np(&actions, gitStage?.directory.value ?? prepared.directory.value) == 0,
              posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0,
              posix_spawn_file_actions_adddup2(&actions, output, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, output, STDERR_FILENO) == 0 else {
            throw NativeAgentCommandFailure.unavailable
        }
        let isFullAccess = prepared.nodeAdmission == nil && prepared.verificationProtectedRoots == nil && prepared.isFullAccess
        let executable: String
        var arguments: [String]
        if let gitStage {
            guard let profile else { throw NativeAgentCommandFailure.unavailable }
            guard let tool = prepared.gitInitTool else { throw NativeAgentCommandFailure.unavailable }
            try tool.revalidate()
            let git = tool.executable
            executable = tool.sandboxExecutable.path
            arguments = [executable, "-f", profile.path,
                         "-D", "GIT=\(git.path)", "-D", "REPO=\(gitStage.path)",
                         "-D", "SCRATCH=\(scratch.path)",
                         "-D", "GITDIR=\(gitStage.path)/.git"]
            arguments += [git.path, "init", "--quiet", "--template=\(scratch.path)/empty-git-template"]
        } else if isFullAccess {
            executable = "/usr/bin/sandbox-exec"
            arguments = [executable, "-D", "USER_HOME=\(FileManager.default.homeDirectoryForCurrentUser.path)",
                         "-p", NativeAgentCommandSandbox.directProjectDockerBoundary
                            + NativeAgentCommandSandbox.recoveryDenials(rootCount: prepared.recoveryDeniedPaths.count,
                                ancestorCount: prepared.recoveryAncestorPaths.count)]
            arguments += recoveryParameters(prepared)
            arguments += ["/bin/sh", "-c", prepared.review.command]
        } else {
            executable = "/usr/bin/sandbox-exec"
            if let readOnlyPolicy { arguments = [executable, "-p", readOnlyPolicy] }
            else if let profile { arguments = [executable, "-f", profile.path] }
            else { throw NativeAgentCommandFailure.unavailable }
            arguments += ["-D", "WORKSPACE=\(prepared.root.url.path)", "-D", "SCRATCH=\(scratch.path)"]
            if let protectedRoots = prepared.verificationProtectedRoots {
                arguments += protectedRoots.enumerated().flatMap { index, root in
                    ["-D", "VERIFICATION_DENY_\(index)=\(root.standardizedFileURL.resolvingSymlinksInPath().path)"]
                }
            }
            if let protectedRoots = prepared.restrictedWriteRoots {
                arguments += protectedRoots.enumerated().flatMap { index, root in
                    ["-D", "COMMAND_WRITE_DENY_\(index)=\(root.path)"]
                }
            }
            arguments += recoveryParameters(prepared)
            if let node = prepared.nodeAdmission {
                arguments += NativeAgentCommandSandbox.nodeParameters(executablePath: node.executablePath, imagePaths: node.imagePaths)
                arguments += node.effectiveArguments
            } else {
                arguments += ["/bin/sh", "-c", prepared.review.command]
            }
        }
        var argv = arguments.map { strdup($0) } + [nil]
        // Node documents an empty OPENSSL_CONF as disabling ambient OpenSSL
        // configuration. Do not admit Homebrew/user config or optional modules.
        let environment = gitStage == nil
            ? NativeAgentCommandSandbox.environment(scratch: scratch, fullAccess: isFullAccess)
                + (prepared.nodeAdmission == nil ? [] : ["OPENSSL_CONF="])
            : NativeGitReadSandbox.environment(scratch: scratch).map { "\($0.key)=\($0.value)" }
                + ["GIT_TEMPLATE_DIR=\(scratch.path)/empty-git-template"]
        var envp = environment.map { strdup($0) } + [nil]
        defer { argv.compactMap { $0 }.forEach { free($0) }; envp.compactMap { $0 }.forEach { free($0) } }
        guard argv.dropLast().allSatisfy({ $0 != nil }), envp.dropLast().allSatisfy({ $0 != nil }) else {
            throw NativeAgentCommandFailure.unavailable
        }
        try prepared.validate()
        try prepared.validateRestrictedBoundary()
        if let gitStage { try gitStage.validate(); try NativeAgentGitInitStaging.requireAbsent(root: prepared.root) }
        try prepared.gitInitTool?.revalidate()
        try prepared.nodeAdmission?.validateMetadata(deadline: deadline, cancelled: { cancellation.isCancelled })
        return try authorization.performAuthorized(grantID: grantID) {
            guard !cancellation.isCancelled else { throw NativeAgentCommandFailure.inactive }
            guard DispatchTime.now().uptimeNanoseconds < deadline else { throw NativeAgentCommandFailure.admissionTimedOut }
            try prepared.gitInitTool?.revalidate()
            if let gitStage { try gitStage.validate(); try NativeAgentGitInitStaging.requireAbsent(root: prepared.root) }
            var process: pid_t = 0
            let result = posix_spawn(&process, executable, &actions, &attributes, &argv, &envp)
            guard result == 0, process > 0 else { throw NativeAgentCommandFailure.unavailable }
            return process
        }
    }

    private static func hasLiveMembers(group: pid_t, exitedLeader: pid_t) throws -> Bool {
        let required = proc_listpids(UInt32(PROC_PGRP_ONLY), UInt32(group), nil, 0)
        guard required >= 0, required <= 4_194_304 else { throw NativeAgentCommandFailure.unavailable }
        // Extra space handles forks between the sizing call and enumeration.
        let capacity = max(256, Int(required) / MemoryLayout<pid_t>.size + 256)
        var processes = [pid_t](repeating: 0, count: capacity)
        let bytes = processes.withUnsafeMutableBytes {
            proc_listpids(UInt32(PROC_PGRP_ONLY), UInt32(group), $0.baseAddress, Int32($0.count))
        }
        guard bytes >= 0, bytes < processes.count * MemoryLayout<pid_t>.size else { throw NativeAgentCommandFailure.unavailable }
        for process in processes.prefix(Int(bytes) / MemoryLayout<pid_t>.size) where process > 0 {
            // WNOWAIT has already proved this exact child exited, and its PID
            // remains reserved. Darwin may deny proc_pidinfo for zombies even
            // while kill(pid,0) succeeds; do not mistake our anchor for a live
            // or uninspectable descendant.
            if process == exitedLeader { continue }
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            let read = proc_pidinfo(process, PROC_PIDTBSDINFO, 0, &info, size)
            if read != size {
                if kill(process, 0) != 0, errno == ESRCH { continue }
                throw NativeAgentCommandFailure.unavailable
            }
            if info.pbi_pgid == UInt32(group), info.pbi_status != UInt32(SZOMB) { return true }
        }
        return false
    }

    private static func finishCleanup(process: pid_t, prepared: NativeAgentPreparedCommand, scratch: URL,
                                      cancellation: NativeAgentCommandCancellation) {
        // No task or timer ever acquires this PID after this function reaps it.
        while true {
            var info = siginfo_t()
            let result = waitid(P_PID, id_t(process), &info, WEXITED | WNOHANG | WNOWAIT)
            if result < 0, errno != EINTR { cancellation.markSettled(false); return }
            kill(-process, SIGKILL)
            if result == 0, info.si_pid == process, (try? hasLiveMembers(group: process, exitedLeader: process)) == false {
                var status: Int32 = 0
                while waitpid(process, &status, 0) < 0 && errno == EINTR { }
                withExtendedLifetime(prepared) { try? FileManager.default.removeItem(at: scratch) }
                cancellation.markSettled(true)
                return
            }
            usleep(100_000)
        }
    }
}
