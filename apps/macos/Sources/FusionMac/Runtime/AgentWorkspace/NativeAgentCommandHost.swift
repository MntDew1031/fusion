import Darwin
import Foundation
import FusionCore

struct NativeAgentCommandReview: Identifiable, Equatable, Sendable {
    let id: UUID
    let command: String
    let projectRootPath: String
    let workingDirectory: String
    let timeoutSeconds: Int
    var nodeRuntime: NativeAgentNodeReview? = nil
    var networkRequest: NativeAgentCommandNetworkRequest? = nil
    var shellNetwork: NativeAgentShellNetworkApproval? = nil
    var tabBlockers: [NativeAgentCommandTabBlocker] = []
    var gitCommitMessage: String? = nil
    var initializesGitRepository = false
    var projectWriteDeniedBeforeApproval = false
    var projectDeletionDeniedBeforeApproval = false

    var deniedBeforeApproval: Bool { projectWriteDeniedBeforeApproval || projectDeletionDeniedBeforeApproval }

    var isOfflineProjectCommand: Bool {
        networkRequest == nil && shellNetwork == nil && gitCommitMessage == nil && !initializesGitRepository
    }

    func requiresApproval(mode: NativeAgentApprovalMode, sandboxVerified: Bool = false) -> Bool {
        if !tabBlockers.isEmpty || initializesGitRepository || gitCommitMessage != nil { return true }
        if mode == .fullAccess { return false }
        if let shellNetwork {
            return mode == .askForApproval || !shellNetwork.allowsAutomaticApproval || !sandboxVerified
        }
        if let networkRequest { return mode == .askForApproval || networkRequest.needsExplicitReview }
        if sandboxVerified, offlineReviewOperands != nil { return false }
        return mode.requiresApproval(for: .command)
    }

    private static let externalToolNames: Set<Substring> = [
        "curl", "wget", "ssh", "scp", "sftp", "ftp", "nc", "ncat", "netcat", "socat",
        "telnet", "ping", "ping6", "dig", "nslookup", "docker", "docker-compose",
        "podman", "node", "fusion-node", "npm", "npx", "sudo",
    ]
    private static let remoteGitOperations: Set<Substring> = [
        "clone", "fetch", "pull", "push", "ls-remote", "submodule",
    ]

    /// These hints can require review. They never expand the offline profile or
    /// authorize a command based on its text. Programs can attempt operations
    /// that are absent from these words, so Seatbelt is still the boundary.
    var offlineReviewOperands: [String]? {
        guard networkRequest == nil, shellNetwork == nil else { return nil }
        if nodeRuntime != nil {
            guard let script = try? NativeAgentNodeAdmission.scriptArgument(command) else { return nil }
            return [script]
        }
        let words = command.split { $0.isWhitespace || "\"'();|&<>=`".contains($0) }
        let names = words.compactMap { $0.split(separator: "/").last }
        guard !names.contains(where: Self.externalToolNames.contains),
              !(names.contains("git") && names.contains(where: Self.remoteGitOperations.contains))
        else { return nil }
        var paths: Set<String> = []
        for word in words {
            let components = word.split(separator: "/")
            if word.hasPrefix("/") || word.contains("://") || components.contains("..") { return nil }
            let path = components.filter { $0 != "." }.joined(separator: "/")
            if path.isEmpty || path.hasPrefix("-") { continue }
            if NativeWorkspaceToolLimits.validPath(path) { paths.insert(path) }
        }
        return Array(paths)
    }
}

struct NativeAgentNodeReview: Equatable, Sendable {
    let summary: String
    let imagePaths: [String]
    let effectiveArguments: [String]
    var observation: NativeChatToolNodeReview? = nil
}

enum NativeAgentCommandFailure: Error, LocalizedError, Equatable {
    case invalidRequest, inactive, pending, unavailable, unsafeTree, linkedGitdir, unsafeGitControls, admissionTimedOut, nodeTimeout, unsupportedNetworkRequest, networkNotAvailable, dockerRequiresSeparateTool, unsupportedGitMetadata, gitRepositoryAlreadyExists
    var errorDescription: String? {
        switch self {
        case .invalidRequest: "Use a nonempty command of at most 8192 UTF-8 bytes, a relative workspace directory, and a timeout of 1–120 seconds."
        case .nodeTimeout: "Direct Node commands allow at most 115 seconds, reserving bounded cleanup and final identity checks within the existing execution limit."
        case .unsupportedNetworkRequest: "The narrow native HTTP transport accepts a literal curl GET or HEAD with one URL and basic flags."
        case .networkNotAvailable: "This command grant stays offline. A regular chat command can request a one-time network review."
        case .dockerRequiresSeparateTool: "Use a standalone Docker command through this chat’s Docker access."
        case .unsupportedGitMetadata: "Use a standalone git init, or review staged changes and commit in Fusion’s Git Changes. This Git metadata command was not launched."
        case .gitRepositoryAlreadyExists: "A Git metadata path already exists here. Fusion will not reinitialize or replace it."
        case .inactive: "This command review or command access grant is no longer active."
        case .pending: "Another command is awaiting review or still running."
        case .admissionTimedOut: "The command timeout expired during workspace inspection or launch admission."
        case .unsafeTree: "Commands require a fully inspected workspace with no hard-linked files, mounted folders, or special files. The scan is limited to 50000 entries, 64 levels, 4096 entries per directory, and five seconds. No command was launched."
        case .linkedGitdir: "Verification cannot run in a linked Git worktree because its .git file can redirect metadata writes. No command was launched."
        case .unsafeGitControls: "Command access cannot verify this project’s Git metadata boundary."
        case .unavailable: "The project command sandbox or its process supervision is unavailable. No command was launched."
        }
    }
}

/// The only callers allowed to use the longer limit are native Local Worker
/// owners resolving an immutable task declaration. Ordinary model-supplied
/// project commands continue to use the default reviewed policy.
enum NativeAgentCommandTimeoutPolicy: Sendable, Equatable {
    case reviewedProjectCommand
    case declaredLocalWorkerCommand
    case projectVerification

    var maximumSeconds: Int {
        switch self {
        case .reviewedProjectCommand: 120
        case .declaredLocalWorkerCommand, .projectVerification: 600
        }
    }
}

/// Commands require a separate, fresh native grant. Nothing in a model request
/// can promote a read/editor grant into command authority.
actor NativeAgentCommandHost {
    nonisolated let grantID: String
    nonisolated let rootIdentity: ProjectFileIdentity
    private var root: AgentWorkspaceRoot?
    private let timeoutPolicy: NativeAgentCommandTimeoutPolicy
    private let protectedPaths: NativeAgentProtectedPaths
    private let expectedRootIdentity: ProjectFileIdentity?
    private var pending: NativeAgentPreparedCommand?
    private var running: NativeAgentCommandCancellation?
#if DEBUG && !FUSION_RELEASE_BUILD
    private var settlementTestControl: NativeAgentCommandSettlementTestControl?

    /// Delays only publication of real worker settlement; never replaces launch
    /// or process supervision. Must be installed before an execution is admitted.
    func setSettlementTestControl(_ control: NativeAgentCommandSettlementTestControl?) {
        precondition(running == nil)
        settlementTestControl = control
    }
#endif

    init(
        rootURL: URL,
        grantID: String,
        protectedPaths: NativeAgentProtectedPaths = .fusionPrivateStorage,
        timeoutPolicy: NativeAgentCommandTimeoutPolicy = .reviewedProjectCommand,
        expectedRootIdentity: ProjectFileIdentity? = nil,
        recoveryLocation: NativeAgentRecoveryLocation = .applicationSupport
    ) throws {
        guard NativeWorkspaceToolLimits.validID(grantID) else { throw NativeAgentCommandFailure.invalidRequest }
        try protectedPaths.validateGrantRoot(rootURL)
        let root = try AgentWorkspaceRoot(url: rootURL, recoveryLocation: recoveryLocation)
        try protectedPaths.validateGrantRoot(rootURL, openedRootDescriptor: root.descriptor.value)
        var metadata = stat()
        guard fstat(root.descriptor.value, &metadata) == 0 else { throw NativeAgentCommandFailure.unavailable }
        self.root = root
        self.grantID = grantID
        let openedIdentity = try ProjectDescriptorIdentity(metadata: metadata).fileIdentity
        guard expectedRootIdentity == nil || openedIdentity == expectedRootIdentity else { throw AgentWorkspaceFailure.changed }
        rootIdentity = openedIdentity
        self.timeoutPolicy = timeoutPolicy
        self.protectedPaths = protectedPaths
        self.expectedRootIdentity = expectedRootIdentity
    }

    func prepare(command: String, workingDirectory: String = ".", timeoutSeconds: Int = 30,
                 fullAccess: Bool = false, requestsNetwork: Bool = false) throws -> NativeAgentCommandReview {
        try Task.checkCancellation()
        guard let root else { throw NativeAgentCommandFailure.inactive }
        if running?.state == .confirmed { running = nil }
        guard pending == nil, running == nil else { throw NativeAgentCommandFailure.pending }
        guard !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              command.utf8.count <= 8192, !command.contains("\0"),
              (1...timeoutPolicy.maximumSeconds).contains(timeoutSeconds),
              NativeWorkspaceToolLimits.validPath(workingDirectory, allowRoot: true),
              !workingDirectory.split(separator: "/").contains(where: { AgentWorkspaceRoot.isRecoveryName($0) }) else {
            throw NativeAgentCommandFailure.invalidRequest
        }
        let isFullAccess = fullAccess && timeoutPolicy == .reviewedProjectCommand
        let gitIntent = timeoutPolicy == .reviewedProjectCommand && !isFullAccess
            ? NativeAgentGitMetadataIntent.classify(command) : nil
        if gitIntent == .unsupported { throw NativeAgentCommandFailure.unsupportedGitMetadata }
        if gitIntent != nil, workingDirectory != "." || requestsNetwork {
            throw NativeAgentCommandFailure.unsupportedGitMetadata
        }
        if gitIntent == .initializeRepository {
            try NativeAgentGitInitStaging.requireAbsent(root: root)
        }
        let gitInitTool = gitIntent == .initializeRepository ? try NativeGitToolLocator.fixedInitTool() : nil
        guard !NativeAgentDockerCommandPolicy.recognizes(command: command) else {
            throw NativeAgentCommandFailure.dockerRequiresSeparateTool
        }
        guard !requestsNetwork || timeoutPolicy == .reviewedProjectCommand else {
            throw NativeAgentCommandFailure.networkNotAvailable
        }
        if !isFullAccess, root.url.pathComponents.contains(where: { [".git", ".agents", ".codex", ".aws"].contains($0.lowercased()) }) {
            throw NativeAgentCommandFailure.unsafeGitControls
        }
        let (directory, chain) = try root.open(path: workingDirectory, directory: true)
        let reviewedProjectCommand = !isFullAccess && timeoutPolicy == .reviewedProjectCommand
        let script = reviewedProjectCommand && gitIntent == nil ? try NativeAgentNodeAdmission.scriptArgument(command) : nil
        if script != nil {
            guard !requestsNetwork else { throw NativeAgentCommandFailure.networkNotAvailable }
            guard timeoutSeconds <= 115 else { throw NativeAgentCommandFailure.nodeTimeout }
        }
        let node = script != nil
            ? try NativeAgentNodeAdmission.prepare(command: command, root: root, workingDirectory: workingDirectory) : nil
        let literalHTTP = reviewedProjectCommand && node == nil && gitIntent == nil
            ? try? NativeAgentCommandNetworkRequest.prepare(command: command, workingDirectory: workingDirectory) : nil
        let shellNetwork = reviewedProjectCommand && node == nil && gitIntent == nil
            ? NativeAgentShellNetworkApproval.prepare(command: command, workingDirectory: workingDirectory,
                explicitlyRequested: requestsNetwork, literalHTTP: literalHTTP) : nil
        let restrictedRoots = reviewedProjectCommand ? try protectedPaths.restrictedWritePaths(projectRoot: root.url) : nil
        var review = NativeAgentCommandReview(id: UUID(), command: command, projectRootPath: root.url.path,
            workingDirectory: workingDirectory,
            timeoutSeconds: timeoutSeconds, nodeRuntime: try node.map {
                .init(summary: $0.summary, imagePaths: $0.imagePaths, effectiveArguments: $0.effectiveArguments,
                      observation: try $0.reviewObservation())
            }, networkRequest: shellNetwork == nil ? literalHTTP : nil, shellNetwork: shellNetwork)
        if gitIntent == .initializeRepository { review.initializesGitRepository = true }
        if case .some(.reviewStagedCommit(let message)) = gitIntent { review.gitCommitMessage = message }
        pending = .init(root: root, directory: directory, chain: chain, review: review, nodeAdmission: node,
                        verificationProtectedRoots: timeoutPolicy == .projectVerification ? protectedPaths.protectedRoots : nil,
                        isFullAccess: isFullAccess,
                        expectedRootIdentity: expectedRootIdentity,
                        protectGitControls: timeoutPolicy == .reviewedProjectCommand && !fullAccess &&
                            gitIntent != .initializeRepository,
                        restrictedWriteRoots: restrictedRoots, protectedPathPolicy: restrictedRoots == nil ? nil : protectedPaths,
                        recoveryDeniedPaths: protectedPaths.recoveryOnly.sandboxDeniedPaths,
                        recoveryAncestorPaths: try protectedPaths.recoveryOnly.sandboxProtectedAncestorPaths(includingDirectory: root.descriptor.value),
                        gitInitTool: gitInitTool)
        return review
    }

    /// The only executable in this probe is a fixed system no-op. The actual
    /// command still has to start through the same sandbox in the worker.
    func verifyAutomaticSandbox(reviewID: UUID) async -> Bool {
        guard let prepared = pending, prepared.review.id == reviewID, prepared.protectGitControls else { return false }
        let profile: String
        if let shellNetwork = prepared.review.shellNetwork {
            guard shellNetwork.allowsAutomaticApproval else { return false }
            profile = NativeAgentCommandSandbox.networkProjectProfile
        } else {
            guard let operands = prepared.review.offlineReviewOperands,
                  !operands.contains(where: { Self.operandRequiresReview($0, in: prepared) }) else { return false }
            profile = NativeAgentCommandSandbox.projectProfile
        }
        let workspace = prepared.root.url.path
        let admission = NativeOwnedReadProcess.Admission(deadline: .now.advanced(by: .seconds(2)))
        guard let child = try? NativeOwnedReadProcess.launch(
            executable: URL(fileURLWithPath: "/usr/bin/sandbox-exec"),
            arguments: ["-p", profile,
                        "-D", "WORKSPACE=\(workspace)", "-D", "SCRATCH=\(workspace)", "/usr/bin/true"],
            cwdDescriptor: prepared.directory.value, environment: ["LANG": "C", "LC_ALL": "C"],
            lifetime: prepared, admission: admission
        ) else { return false }
        guard case .settled(let capture) = await child.result(),
              capture.snapshot.termination == .exited, capture.snapshot.process == .confirmed,
              capture.exitCode == 0, capture.stdout.isEmpty, capture.stderr.isEmpty,
              pending?.review.id == reviewID
        else { return false }
        return true
    }

    private static func operandRequiresReview(_ path: String, in prepared: NativeAgentPreparedCommand) -> Bool {
        // The words aren't a shell parse. Missing operands may be names of
        // new files, program arguments or plain text. Review obvious existing
        // links and special files without following them during preparation.
        let components = path.split(separator: "/")
        var current = prepared.directory
        var metadata = stat()
        for (index, component) in components.enumerated() {
            let name = String(component)
            guard fstatat(current.value, name, &metadata, AT_SYMLINK_NOFOLLOW) == 0 else {
                return errno != ENOENT && errno != ENOTDIR
            }
            let kind = metadata.st_mode & S_IFMT
            guard metadata.st_dev == prepared.root.identity.device,
                  kind == S_IFREG || kind == S_IFDIR else { return true }
            if index < components.count - 1, kind == S_IFDIR {
                guard let next = try? AgentWorkspaceDescriptor(
                    Darwin.openat(current.value, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
                ) else { return true }
                current = next
            } else { return false }
        }
        return false
    }

    func cancelPending(reviewID: UUID) {
        if pending?.review.id == reviewID { pending = nil }
    }

    /// Read-only continuity check for a failed admission. Unlike validate(),
    /// task cancellation alone cannot make a still-current root appear stale.
    func hasCurrentRootIdentity() -> Bool {
        guard let root else { return false }
        return (try? root.validateIdentity()) != nil
    }

    func revoke() async {
        pending = nil
        running?.cancel()
        root = nil
    }

    /// Returns true only once native supervision has confirmed settlement.
    /// False means ownership was unexpectedly lost: the UI must keep its hold.
    func waitForSettlement() async -> Bool {
        guard let operation = running else { return true }
        let confirmed = await operation.waitForSettlement()
        if confirmed, running === operation { running = nil }
        return confirmed
    }

    func execute(reviewID: UUID, authorization: NativeWorkspacePublicationFence,
                 onOutput: @escaping @Sendable (String) -> Void = { _ in }) async -> NativeWorkspaceToolResult {
        await executeWithSettlement(reviewID: reviewID, authorization: authorization, onOutput: onOutput).result
    }

    func executeWithSettlement(reviewID: UUID, authorization: NativeWorkspacePublicationFence,
                               approvedProjectWrite: Bool = false,
                               onOutput: @escaping @Sendable (String) -> Void = { _ in }) async -> NativeAgentCommandExecutionOutcome {
        guard root != nil, running == nil, let prepared = pending, prepared.review.id == reviewID,
              !prepared.probeUsed || (prepared.verifiedProbeDenial && approvedProjectWrite) else {
            return .notStarted("The reviewed command is no longer active.")
        }
        pending = nil // A review is consumed before launch, including launch failure.
        return await runPrepared(prepared, authorization: authorization, probe: nil, onOutput: onOutput)
    }

    /// The exact action remains reserved while the native probe enforces its write boundary.
    func probeProjectWrites(reviewID: UUID, authorization: NativeWorkspacePublicationFence,
                            probe: NativeAgentCommandWriteProbe = .allWrites) async
        -> NativeAgentCommandExecutionOutcome {
        guard root != nil, running == nil, var prepared = pending, prepared.review.id == reviewID,
              !prepared.probeUsed, !prepared.isFullAccess, prepared.protectGitControls,
              prepared.review.isOfflineProjectCommand else {
            return .notStarted("The read-only command check is unavailable.")
        }
        prepared.probeUsed = true
        pending = prepared
        let outcome = await runPrepared(prepared, authorization: authorization, probe: probe, onOutput: { _ in })
        if pending?.review.id == reviewID, outcome.readOnlyWriteDenied, outcome.settlement.state == .confirmed {
            pending?.verifiedProbeDenial = true
        }
        return outcome
    }

    private func runPrepared(_ prepared: NativeAgentPreparedCommand, authorization: NativeWorkspacePublicationFence,
                             probe: NativeAgentCommandWriteProbe?, onOutput: @escaping @Sendable (String) -> Void) async
        -> NativeAgentCommandExecutionOutcome {
        let cancellation = NativeAgentCommandCancellation()
#if DEBUG && !FUSION_RELEASE_BUILD
        if probe == nil { cancellation.settlementTestControl = settlementTestControl }
#endif
        running = cancellation
        let grant = grantID
        let reportProjectChanges = timeoutPolicy == .reviewedProjectCommand
        let receipt: NativeAgentCommandReceipt = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let result = NativeAgentCommandWorker.run(prepared, grantID: grant, authorization: authorization,
                        cancellation: cancellation, probe: probe,
                        reportProjectChanges: reportProjectChanges, onOutput: onOutput)
                    continuation.resume(returning: result)
                }
            }
        } onCancel: { cancellation.cancel() }
        // The worker settles every launched operation. Only native refusal has
        // no process to settle. Result JSON is never a cleanup authority.
        if !receipt.launched { cancellation.markSettled(true) }
        if cancellation.state == .confirmed {
            if running === cancellation { running = nil }
        }
        else if cancellation.state == .pending {
            Task { [self] in
                if await cancellation.waitForSettlement(), running === cancellation { running = nil }
            }
        }
        return .init(result: receipt.result, settlement: .init(operation: cancellation),
            readOnlyWriteDenied: receipt.readOnlyWriteDenied, verifiedChangeSummary: receipt.verifiedChangeSummary,
            launched: receipt.launched)
    }
}

enum NativeAgentCommandSettlementState: Sendable, Equatable {
    case pending, confirmed, lost
}

/// The opaque native operation behind a command receipt. The runtime can only
/// observe or cancel this operation; it cannot turn a receipt into settlement
/// evidence. Docker uses the same boundary for its local client process while
/// keeping daemon/container state separate in its receipt.
protocol NativeAgentCommandSettlementOperation: AnyObject, Sendable {
    var state: NativeAgentCommandSettlementState { get }
    func cancel()
    func waitForSettlement() async -> Bool
}

struct NativeAgentCommandExecutionOutcome: Sendable {
    let result: NativeWorkspaceToolResult
    let settlement: NativeAgentCommandProcessSettlement
    var readOnlyWriteDenied = false
    var verifiedChangeSummary: String?
    var launched = true

    static func notStarted(_ message: String) -> Self {
        let operation = NativeAgentCommandCancellation()
        operation.markSettled(true)
        return .init(result: NativeAgentCommandReceipt.notLaunched(message).result,
            settlement: .init(operation: operation), launched: false)
    }
}

/// An exact, native-minted process ownership receipt. Adapters may observe or
/// cancel this operation, but cannot construct a handle or assert settlement.
final class NativeAgentCommandProcessSettlement: @unchecked Sendable {
    private let operation: any NativeAgentCommandSettlementOperation
    init(operation: any NativeAgentCommandSettlementOperation) { self.operation = operation }
    var state: NativeAgentCommandSettlementState { operation.state }
    func cancel() { operation.cancel() }
    func waitForSettlement() async -> Bool { await operation.waitForSettlement() }
}

struct NativeAgentPreparedCommand: @unchecked Sendable {
    let root: AgentWorkspaceRoot
    let directory: AgentWorkspaceDescriptor
    let chain: [AgentWorkspaceMetadata]
    let review: NativeAgentCommandReview
    var nodeAdmission: NativeAgentNodeAdmission? = nil
    var verificationProtectedRoots: [URL]? = nil
    var isFullAccess = false
    var expectedRootIdentity: ProjectFileIdentity? = nil
    var protectGitControls = false
    var restrictedWriteRoots: [URL]? = nil
    var protectedPathPolicy: NativeAgentProtectedPaths? = nil
    var recoveryDeniedPaths: [String] = []
    var recoveryAncestorPaths: [String] = []
    var gitInitTool: NativeGitToolLocator.FixedInitTool? = nil
    var probeUsed = false
    var verifiedProbeDenial = false

    func validateRestrictedBoundary() throws {
        if let protectedPathPolicy, let restrictedWriteRoots {
            guard try protectedPathPolicy.restrictedWritePaths(projectRoot: root.url) == restrictedWriteRoots else {
                throw NativeAgentCommandFailure.unsafeGitControls
            }
        }
    }

    func validate() throws {
        try root.validate()
        if let expectedRootIdentity {
            var metadata = stat()
            guard fstat(root.descriptor.value, &metadata) == 0,
                  try ProjectDescriptorIdentity(metadata: metadata).fileIdentity == expectedRootIdentity else {
                throw AgentWorkspaceFailure.changed
            }
        }
        guard try directory.metadata().sameIdentity(as: chain.last!) else { throw AgentWorkspaceFailure.changed }
        try root.verify(path: review.workingDirectory, directory: true, chain: chain)
    }
}

final class NativeAgentCommandCancellation: @unchecked Sendable, NativeAgentCommandSettlementOperation {
    private let lock = NSLock()
    private var cancelled = false
    private var settlement: Bool?
    private var unsettledGitStage: NativeAgentGitInitStaging?
    private var waiters: [CheckedContinuation<Bool, Never>] = []
#if DEBUG && !FUSION_RELEASE_BUILD
    fileprivate var settlementTestControl: NativeAgentCommandSettlementTestControl?
#endif
    func cancel() {
        lock.withLock { cancelled = true }
#if DEBUG && !FUSION_RELEASE_BUILD
        settlementTestControl?.recordCancellation()
#endif
    }
    var isCancelled: Bool { lock.withLock { cancelled } }
    var state: NativeAgentCommandSettlementState {
        lock.withLock { settlement.map { $0 ? .confirmed : .lost } ?? .pending }
    }
    func retainUnsettledGitStage(_ stage: NativeAgentGitInitStaging) {
        lock.withLock { unsettledGitStage = stage }
    }

    func markSettled(_ confirmed: Bool) {
#if DEBUG && !FUSION_RELEASE_BUILD
        if let settlementTestControl {
            settlementTestControl.receiveNativeSettlement(confirmed) { [self] value in publishSettlement(value) }
            return
        }
#endif
        publishSettlement(confirmed)
    }
    private func publishSettlement(_ confirmed: Bool) {
        let pending: [CheckedContinuation<Bool, Never>] = lock.withLock {
            guard settlement == nil else { return [] }
            settlement = confirmed
            if confirmed { unsettledGitStage = nil }
            let result = waiters; waiters = []; return result
        }
        pending.forEach { $0.resume(returning: confirmed) }
    }
    func waitForSettlement() async -> Bool {
        await withCheckedContinuation { continuation in
            let value: Bool? = lock.withLock {
                if let settlement { return settlement }
                waiters.append(continuation); return nil
            }
            if let value { continuation.resume(returning: value) }
        }
    }
}

#if DEBUG && !FUSION_RELEASE_BUILD
/// Deterministic failure/delay injection after the real worker has settled.
/// There is no API for manufacturing confirmation before that native evidence.
final class NativeAgentCommandSettlementTestControl: @unchecked Sendable {
    private let lock = NSLock()
    private var nativeSettlement: Bool?
    private var publish: (@Sendable (Bool) -> Void)?
    private var released = false
    private var observedCancellation = false

    var hasNativeSettlement: Bool { lock.withLock { nativeSettlement != nil } }
    var cancellationRequested: Bool { lock.withLock { observedCancellation } }
    fileprivate func recordCancellation() { lock.withLock { observedCancellation = true } }

    fileprivate func receiveNativeSettlement(_ confirmed: Bool, publish: @escaping @Sendable (Bool) -> Void) {
        let immediate: Bool? = lock.withLock {
            guard nativeSettlement == nil else { return nil }
            nativeSettlement = confirmed
            if released { return confirmed }
            self.publish = publish
            return nil
        }
        if let immediate { publish(immediate) }
    }

    /// Loss is synthetic failure injection; confirmation always requires the
    /// original worker's true settlement and cannot upgrade a real loss.
    func releaseNativeSettlement(simulateLostOwnership: Bool = false) {
        let pending: ((@Sendable (Bool) -> Void), Bool)? = lock.withLock {
            guard let nativeSettlement, let publish else { return nil }
            self.publish = nil; released = true
            return (publish, nativeSettlement && !simulateLostOwnership)
        }
        if let pending { pending.0(pending.1) }
    }
}
#endif

struct NativeAgentCommandReceipt: Encodable, Sendable {
    let status: String
    let output: String
    let exitCode: Int?
    let terminationSignal: Int?
    let truncated: Bool
    let timedOut: Bool
    let cancelled: Bool
    let launched: Bool
    let cleanupIncomplete: Bool
    let workspaceChanged: Bool
    let message: String
    let readOnlyWriteDenied: Bool
    let verifiedChangeSummary: String?
    private enum CodingKeys: String, CodingKey {
        case status, output, exitCode, terminationSignal, truncated, timedOut, cancelled, launched
        case cleanupIncomplete, workspaceChanged, message, capabilityLimits
    }
    /// Stable host policy surfaced in every receipt so a model does not waste a
    /// turn probing Docker or other unsupported runtime capabilities.
    static let strictSandboxLimits = [
        "no network access",
        "no Docker or daemon socket access",
        "no persistent services or local-port exposure",
        "do not probe alternate hosts after a sandbox denial",
    ]
    static let networkSandboxLimits = [
        "outbound IP networking in this one run",
        "project and scratch writes only, with protected paths read-only",
        "no Docker or daemon socket access",
        "no persistent services or local-port exposure",
    ]
    let capabilityLimits: [String]?

    init(status: String, output: String, exitCode: Int?, terminationSignal: Int?,
         truncated: Bool, timedOut: Bool, cancelled: Bool, launched: Bool,
         cleanupIncomplete: Bool, workspaceChanged: Bool, message: String,
         capabilityLimits: [String]? = NativeAgentCommandReceipt.strictSandboxLimits,
         readOnlyWriteDenied: Bool = false, verifiedChangeSummary: String? = nil) {
        self.status = status
        self.output = output
        self.exitCode = exitCode
        self.terminationSignal = terminationSignal
        self.truncated = truncated
        self.timedOut = timedOut
        self.cancelled = cancelled
        self.launched = launched
        self.cleanupIncomplete = cleanupIncomplete
        self.workspaceChanged = workspaceChanged
        self.message = message
        self.capabilityLimits = capabilityLimits
        self.readOnlyWriteDenied = readOnlyWriteDenied
        self.verifiedChangeSummary = verifiedChangeSummary
    }

    static func notLaunched(_ message: String, afterReadOnlyCheck: Bool = false) -> Self {
        let ending = afterReadOnlyCheck
            ? " The read-only check changed no project files. No writable command was launched."
            : " No command was launched."
        return .init(status: "notLaunched", output: "", exitCode: nil, terminationSignal: nil,
              truncated: false, timedOut: false, cancelled: false, launched: false,
              cleanupIncomplete: false, workspaceChanged: false, message: message + ending)
    }
    var result: NativeWorkspaceToolResult {
        let success = status == "completed" && exitCode == 0 && !cleanupIncomplete && !workspaceChanged
        guard let bytes = try? JSONEncoder().encode(self), let value = String(data: bytes, encoding: .utf8) else {
            return .init(success: false, output: "The command receipt could not be encoded; workspace files may have changed.")
        }
        return .init(success: success, output: value)
    }
}
