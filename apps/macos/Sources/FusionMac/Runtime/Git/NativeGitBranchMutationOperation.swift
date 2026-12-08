import Darwin
import Foundation
import FusionCore

/// One explicit local branch action. The claimed write lease and repository
/// reservation outlive Git, stream drain, scratch cleanup and result receipt.
final class NativeGitBranchMutationOperation: NativeGitIndexMutationOperating, @unchecked Sendable {
    typealias Outcome = NativeGitIndexMutationOperation.Outcome
    typealias Failure = NativeGitIndexMutationOperation.Failure

    let operationID: UUID
    let generation: UUID
    let selection: ProjectSelectionContext
    let intent: NativeGitIndexMutationIntent
    private let authorization: ProjectRepositoryIndexAuthorization
    private var actionScope: ProjectRepositoryIndexActionScope?
    private let service: any ProjectRepositoryIndexWriteServing
    private let registry: NativeGitRepositoryWriterRegistry
    private let budget: ProjectResourceBudget
    private let deadline: ContinuousClock.Instant
    private let lock = NSLock()
    private var task: Task<Outcome, Never>?
    private var cleanupTask: Task<Bool, Never>?
    private var cancelled = false, owned = false, finished = false, settled = false
    private var cleanupDeadline: ContinuousClock.Instant?
    private var lease: (any ProjectRepositoryIndexWriteLease)?
    private var reservation: NativeGitRepositoryWriterRegistry.Reservation?
    private var locator: NativeGitToolLocator.Operation?
    private var trustedTool: NativeGitToolLocator.Tool?
    private var child: NativeOwnedReadProcess?
    private var admission: NativeOwnedReadProcess.Admission?
    private var scratch: NativeGitIndexMutationScratch?
    private var contentSlot: ProjectResourceBudget.Reservation?
    private var failure: Failure?
    private var diagnostic: String?
    private var branchResult: String?
    private var publicationAdmitted = false
    private var needsInspection = false
    private let policyHome: URL?

    init(authorization: ProjectRepositoryIndexAuthorization, actionScope: ProjectRepositoryIndexActionScope,
         service: any ProjectRepositoryIndexWriteServing,
         registry: NativeGitRepositoryWriterRegistry = .shared,
         operationID: UUID = UUID(), generation: UUID = UUID(),
         deadline: ContinuousClock.Instant = .now.advanced(by: .seconds(30)),
         budget: ProjectResourceBudget, policyHomeForTesting: URL? = nil) {
        self.authorization = authorization; self.actionScope = actionScope; self.service = service
        self.registry = registry; self.operationID = operationID; self.generation = generation
        selection = authorization.selection; intent = authorization.intent
        self.deadline = deadline; self.budget = budget; policyHome = policyHomeForTesting
    }

    var isSettled: Bool { lock.withLock { settled } }
    var latestOutcome: Outcome? { lock.withLock { finished ? outcomeLocked() : nil } }
    private func outcomeLocked() -> Outcome {
        var result = Outcome(operationID: operationID, generation: generation, selection: selection,
            intent: intent, index: .notCommitted, blob: nil, failure: failure,
            needsInspection: needsInspection || !settled, isSettled: settled,
            diagnostic: diagnostic)
        result.branchResult = branchResult
        return result
    }
    private func sharedTask() -> Task<Outcome, Never> {
        lock.withLock {
            if let task { return task }
            let created = Task { [self] in await run() }; task = created; return created
        }
    }
    func result() async -> Outcome {
        if Task.isCancelled { cancel() }
        let shared = sharedTask()
        return await withTaskCancellationHandler { await shared.value } onCancel: { self.cancel() }
    }
    func cancel() {
        let active = lock.withLock { () -> (NativeOwnedReadProcess?, NativeGitToolLocator.Operation?) in
            cancelled = true; admission?.cancel()
            if cleanupDeadline == nil { cleanupDeadline = .now.advanced(by: .seconds(5)) }
            return (child, locator)
        }
        active.0?.cancel(); active.1?.cancel(); _ = sharedTask()
    }
    func drain() async -> Bool {
        cancel()
        while !isSettled {
            _ = beginCleanup()
            if ContinuousClock.now >= lock.withLock({ cleanupDeadline! }) { return isSettled }
            await withCheckedContinuation { continuation in
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(20)) { continuation.resume() }
            }
        }
        return true
    }

    private func check() throws {
        let held = try lock.withLock { () throws -> (any ProjectRepositoryIndexWriteLease)? in
            guard !cancelled else { throw Failure.cancelled }
            guard ContinuousClock.now < deadline else { throw Failure.timedOut }
            return owned ? lease : nil
        }
        do { try held?.actionLiveness.validate(); try held?.serviceLiveness.validate() }
        catch { throw Failure.accessRevoked }
    }
    private func validate(_ held: any ProjectRepositoryIndexWriteLease) async throws {
        try check()
        do { try await held.validate() } catch { throw Failure.accessRevoked }
        try check()
    }
    private func run() async -> Outcome {
        do {
            guard let request = intent.branch,
                  [.createBranch, .switchBranch].contains(intent.action) else { throw Failure.staleSelection }
            let held = try await service.indexWriteLease(authorization: authorization, owner: self)
            lock.withLock { lease = held }
            do { try await held.claim() } catch { throw Failure.leaseNotOwned }
            lock.withLock { owned = true }
            try await validate(held)
            guard held.selection == selection, held.intent == intent else { throw Failure.staleSelection }
            reservation = try registry.acquire(key: held.repositoryKey, owner: self)
            contentSlot = try budget.reserve([.init(.activeContentRead)], windowID: selection.windowID)
            let repository = try repositoryPath(held)
            let storage = NativeGitIndexMutationScratch(budget: budget); scratch = storage
            let locations = try storage.allocate(check: check)
            let resolver = try NativeGitToolLocator.Operation(scratch: locations.locator,
                cwdDescriptor: locations.locatorDescriptor, lifetime: self, deadline: deadline)
            lock.withLock { locator = resolver; if cancelled { resolver.cancel() } }
            let resolved = await resolver.result()
            guard resolver.isSettled else { throw Failure.cleanupIncomplete }
            lock.withLock { locator = nil }
            guard case .ready(let tool) = resolved else { throw Failure.unsupportedTool }
            trustedTool = tool
            try await transact(held, request: request, tool: tool, repository: repository, scratch: locations.home)
        } catch {
            lock.withLock {
                failure = map(error)
                if let refusal = error as? NativeGitMutationHookPolicy.Refusal { diagnostic = refusal.message }
                if publicationAdmitted { needsInspection = true }
            }
        }
        lock.withLock { finished = true }
        if let cleanup = beginCleanup() { _ = await cleanup.value }
        return lock.withLock { outcomeLocked() }
    }

    private func transact(_ held: any ProjectRepositoryIndexWriteLease,
                          request: NativeGitBranchMutationRequest,
                          tool: NativeGitToolLocator.Tool, repository: URL, scratch: URL) async throws {
        let read = try NativeGitReadSandbox.prepare(tool: tool, repository: repository, scratch: scratch)
        let original = try capture(held)
        if let bytes = original.indexBytes { _ = try GitIndexValidation.validate(bytes, check: check) }
        if request.action == .switchTo, let bytes = original.indexBytes {
            let projected = try GitIndexValidation.project(bytes, check: check)
            guard projected.entries.allSatisfy({ !$0.assumeValid && !$0.intentToAdd && $0.stage == 0 }) else {
                throw Failure.unsupportedRepository
            }
        }
        _ = try GitRepositoryConfiguration.validateForIndexMutation(await strictRead(.configuration, read, held))
        let status = try GitStatusParser.parse(await strictRead(.status, read, held))
        guard status.head == request.expectedHead, status.branch == request.expectedBranch,
              case .commit(let head) = status.head else { throw Failure.repositoryChanged }
        let refs = try NativeGitBranchHistory.parseBranches(await strictRead(.branches, read, held), current: status.branch)
        let selected = refs.first { $0.ref == Data(("refs/heads/" + request.name).utf8) && !$0.isRemoteTracking }
        switch request.action {
        case .create: guard selected == nil else { throw Failure.staleSelection }
        case .switchTo: guard selected?.oid == request.targetOID else { throw Failure.repositoryChanged }
        }
        guard try capture(held).controls == original.controls,
              try repositoryPath(held) == repository else { throw Failure.repositoryChanged }
        try await validate(held)
        let checkHooks = try NativeGitCommitIdentity.launch(.hookPath, tool: tool, repository: repository,
            scratch: scratch, home: policyHome ?? FileManager.default.homeDirectoryForCurrentUser)
        let hookPolicy = try await execute(executable: tool.sandboxExecutable, arguments: checkHooks.arguments,
            environment: checkHooks.environment, lease: held, mutating: false)
        try NativeGitMutationHookPolicy.validate(hookPolicy.stdout, exitCode: hookPolicy.exitCode, stderr: hookPolicy.stderr)
        guard try capture(held).controls == original.controls else { throw Failure.repositoryChanged }
        let arguments: [String]
        switch request.action {
        case .create:
            arguments = try NativeGitCommitSandbox.publicationArguments(tool: tool, repository: repository,
                scratch: scratch, kind: .reference,
                gitArguments: ["update-ref", "--no-deref", "--create-reflog", "refs/heads/" + request.name,
                               head, String(repeating: "0", count: 40)])
        case .switchTo:
            arguments = try NativeGitBranchSwitchSandbox.arguments(tool: tool, repository: repository,
                scratch: scratch, branch: request.name)
        }
        let result = try await execute(executable: tool.sandboxExecutable, arguments: arguments,
            environment: NativeGitReadSandbox.environment(scratch: scratch), lease: held, mutating: true,
            checkout: request.action == .switchTo)
        guard result.exitCode == 0 else {
            lock.withLock { diagnostic = String(decoding: result.stderr, as: UTF8.self).prefix(8192).description }
            throw Failure.commandFailed
        }
        try await validate(held)
        let after = try GitStatusParser.parse(await strictRead(.status, read, held))
        switch request.action {
        case .create:
            let listed = try NativeGitBranchHistory.parseBranches(await strictRead(.branches, read, held), current: after.branch)
            guard after.head == status.head, after.branch == status.branch,
                  listed.contains(where: { $0.ref == Data(("refs/heads/" + request.name).utf8) && $0.oid == head }) else {
                throw Failure.repositoryChanged
            }
        case .switchTo:
            guard after.branch == Data(request.name.utf8), after.head == .commit(request.targetOID!) else {
                throw Failure.repositoryChanged
            }
        }
        _ = try capture(held)
        lock.withLock { branchResult = request.name }
    }

    private func strictRead(_ command: NativeGitReadSandbox.Command,
                            _ read: NativeGitReadSandbox.Description,
                            _ held: any ProjectRepositoryIndexWriteLease) async throws -> Data {
        let result = try await execute(executable: read.executable, arguments: read.arguments(for: command),
            environment: read.environment, lease: held, mutating: false)
        guard result.exitCode == 0, result.stderr.isEmpty else { throw Failure.commandFailed }
        return result.stdout
    }
    private func execute(executable: URL, arguments: [String], environment: [String: String],
                         lease held: any ProjectRepositoryIndexWriteLease, mutating: Bool, checkout: Bool = false) async throws
        -> NativeOwnedReadProcess.Capture {
        try await validate(held)
        guard let trustedTool, executable == trustedTool.sandboxExecutable else { throw Failure.unsupportedTool }
        try trustedTool.revalidate()
        let launch = { () throws -> NativeOwnedReadProcess in
            try self.lock.withLock {
                guard !self.cancelled, ContinuousClock.now < self.deadline, self.child == nil else { throw Failure.cancelled }
                if mutating {
                    try NativeGitMutationHookPolicy.refuseActiveHooks(in: held.gitDescriptor, checkout: checkout, budget: self.budget)
                }
                let gate = NativeOwnedReadProcess.Admission(deadline: self.deadline); self.admission = gate
                let process = try NativeOwnedReadProcess.launch(executable: executable, arguments: arguments,
                    cwdDescriptor: held.descriptor, environment: environment, lifetime: self, admission: gate,
                    limits: .init(stdoutBytes: 4 * 1_048_576, stderrBytes: 32 * 1024))
                self.child = process
                if mutating { self.publicationAdmitted = true }
                return process
            }
        }
        let process = try held.actionLiveness.withAdmission { try held.serviceLiveness.withAdmission(launch) }
        let response = await process.result()
        let capture: NativeOwnedReadProcess.Capture
        switch response { case .settled(let value), .incomplete(let value): capture = value }
        guard capture.snapshot.cleanup == .settled else { throw Failure.cleanupIncomplete }
        lock.withLock { child = nil; admission = nil }
        guard capture.snapshot.termination == .exited, capture.snapshot.stdoutEOF,
              capture.snapshot.stderrEOF, capture.snapshot.readersClosed,
              capture.snapshot.process == .confirmed else {
            switch capture.snapshot.termination {
            case .cancelled: throw Failure.cancelled
            case .timedOut: throw Failure.timedOut
            case .outputLimit: throw Failure.tooLarge
            default: throw Failure.commandFailed
            }
        }
        return capture
    }
    private func capture(_ held: any ProjectRepositoryIndexWriteLease) throws -> NativeGitRepositoryControls.Capture {
        try check()
        let value = try NativeGitRepositoryControls.captureIncludingIndex(root: held.descriptor,
            expectedRoot: selection.rootIdentity, budget: budget, check: check)
        guard value.gitIdentity == (try ProjectDescriptorIdentity.read(held.gitDescriptor)) else {
            throw Failure.repositoryChanged
        }
        return value
    }
    private func beginCleanup() -> Task<Bool, Never>? {
        lock.withLock {
            if let cleanupTask { return cleanupTask }
            guard finished, locator == nil || locator!.isSettled,
                  child == nil || child!.snapshot.cleanup == .settled else { return nil }
            child = nil; admission = nil; locator = nil
            let created = Task { [self] in await clean() }; cleanupTask = created; return created
        }
    }
    private func clean() async -> Bool {
        var inspect = lock.withLock { needsInspection }
        if let scratch, scratch.closeAfterDrain() != .removed { inspect = true }
        if owned, let lease { await lease.closeAfterDrain() }
        contentSlot?.release(); contentSlot = nil
        let held = lock.withLock { () -> NativeGitRepositoryWriterRegistry.Reservation? in
            needsInspection = inspect; owned = false; settled = true
            scratch = nil; lease = nil; actionScope = nil; trustedTool = nil
            return reservation
        }
        if let held { _ = registry.release(held) }
        return true
    }
    private func repositoryPath(_ held: any ProjectRepositoryIndexWriteLease) throws -> URL {
        try check()
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(held.descriptor, F_GETPATH, &path) == 0 else { throw Failure.unavailable }
        let url = URL(fileURLWithPath: String(cString: path), isDirectory: true)
        try NativeGitReadSandbox.validateDirectory(url)
        var named = stat()
        guard lstat(url.path, &named) == 0,
              try ProjectDescriptorIdentity(metadata: named).fileIdentity == selection.rootIdentity else {
            throw Failure.repositoryChanged
        }
        return url
    }
    private func map(_ error: Error) -> Failure {
        if let value = error as? Failure { return value }
        if let value = error as? NativeGitRepositoryWriterRegistry.Failure, value == .busy { return .busy }
        if let value = error as? NativeGitRepositoryControls.Failure {
            switch value {
            case .changed: return .repositoryChanged
            case .tooLarge: return .tooLarge
            default: return .unsupportedRepository
            }
        }
        return .unavailable
    }
}

enum NativeGitBranchSwitchSandbox {
    static func arguments(tool: NativeGitToolLocator.Tool, repository: URL, scratch: URL,
                          branch: String) throws -> [String] {
        guard NativeGitBranchMutationRequest.validName(branch) else { throw NativeGitReadSandbox.Failure.unsupportedPath }
        _ = try NativeGitReadSandbox.prepare(tool: tool, repository: repository, scratch: scratch)
        // Git's default checkout check protects tracked edits; the extra flag
        // also refuses ignored files that a switch would otherwise overwrite.
        return ["-D", "GIT=" + tool.executable.path, "-D", "REPO=" + repository.path,
                "-D", "SCRATCH=" + scratch.path, "-p",
                NativeGitReadSandbox.profile + "\n(allow file-write* (subpath (param \"REPO\")))",
                tool.executable.path] + NativeGitReadSandbox.commonArguments(repository: repository) +
            ["switch", "--no-guess", "--no-overwrite-ignore", "--no-recurse-submodules", "--", branch]
    }
}
