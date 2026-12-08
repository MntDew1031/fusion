import Darwin
import Foundation
import FusionCore

/// One explicit destination-granted action. The window retains this owner and
/// action scope through actual process/worker settlement; cancellation is not
/// rollback. Failed writes require inspection and never trigger automatic retry.
final class NativeGitWorktreeOperation: NativeGitIndexMutationOperating, @unchecked Sendable {
    enum Failure: Error, Equatable, Sendable {
        case cancelled, timedOut, unavailable, changed, invalidRequest, dirtyWorktree
        case commandFailed, cleanupIncomplete, unsupportedIndex, unsupportedRepository
    }
    struct TestHooks: Sendable {
        var beforeRemovalAdmission: (@Sendable () -> Void)?
        var policyHome: URL?
    }
    typealias Outcome = NativeGitIndexMutationOperation.Outcome
    let operationID: UUID
    let generation: UUID
    var selection: ProjectSelectionContext { authorization.selection }
    var intent: NativeGitIndexMutationIntent { authorization.intent }
    private let authorization: ProjectRepositoryIndexAuthorization
    private var actionScope: ProjectRepositoryIndexActionScope?
    private let service: any ProjectRepositoryIndexWriteServing
    private let destination: NativeGitWorktreeDestinationGrant
    private let registry: NativeGitRepositoryWriterRegistry
    private let budget: ProjectResourceBudget
    private let deadline: ContinuousClock.Instant
    private let hooks: TestHooks
    private let lock = NSLock()
    private var task: Task<Outcome, Never>?
    private var cleanupTask: Task<Bool, Never>?
    private var lease: (any ProjectRepositoryIndexWriteLease)?
    private var ownsDestination = false
    private var ownsLease = false, cancelled = false, finished = false, settled = false
    private var process: NativeOwnedReadProcess?
    private var admission: NativeOwnedReadProcess.Admission?
    private var locator: NativeGitToolLocator.Operation?
    private var scratch: NativeGitIndexMutationScratch?
    private var reservation: NativeGitRepositoryWriterRegistry.Reservation?
    private var contentReservation: ProjectResourceBudget.Reservation?
    private var cleanupDeadline: ContinuousClock.Instant?
    private var succeeded = false, attemptedWrite = false
    private var failure: Failure?
    private var diagnostic: String?
    private var removalIndex: RemovalIndex?
    private var cleanupNeedsInspection = false

    init(authorization: ProjectRepositoryIndexAuthorization, actionScope: ProjectRepositoryIndexActionScope,
         service: any ProjectRepositoryIndexWriteServing, destination: NativeGitWorktreeDestinationGrant,
         budget: ProjectResourceBudget, registry: NativeGitRepositoryWriterRegistry = .shared,
         operationID: UUID = UUID(), generation: UUID = UUID(),
         deadline: ContinuousClock.Instant = .now.advanced(by: .seconds(30)),
         hooksForTesting: TestHooks = .init()) {
        self.operationID = operationID; self.generation = generation; hooks = hooksForTesting
        self.authorization = authorization; self.actionScope = actionScope; self.service = service
        self.destination = destination; self.budget = budget; self.registry = registry; self.deadline = deadline
    }
    var isSettled: Bool { lock.withLock { settled } }
    var latestOutcome: Outcome? { lock.withLock { finished } ? outcome() : nil }
    private func outcome() -> Outcome {
        let state = lock.withLock { (settled, cleanupNeedsInspection) }
        let mapped: NativeGitIndexMutationOperation.Failure?
        switch failure {
        case .cancelled: mapped = .cancelled
        case .timedOut: mapped = .timedOut
        case .changed, .dirtyWorktree: mapped = .repositoryChanged
        case .invalidRequest: mapped = .staleSelection
        case .commandFailed: mapped = .commandFailed
        case .cleanupIncomplete: mapped = .cleanupIncomplete
        case .unavailable: mapped = .unavailable
        case .unsupportedIndex, .unsupportedRepository: mapped = .unsupportedRepository
        case nil: mapped = nil
        }
        var value = Outcome(operationID: operationID, generation: generation, selection: selection,
            intent: intent, index: .notCommitted, blob: nil, failure: state.0 ? mapped : .cleanupIncomplete,
            needsInspection: state.1 || (attemptedWrite && (!succeeded || !state.0)), isSettled: state.0,
            diagnostic: diagnostic)
        if succeeded { value.worktreeResult = intent.worktree?.action == .create ? "Created worktree" : "Removed worktree" }
        return value
    }
    private func sharedTask() -> Task<Outcome, Never> {
        lock.withLock {
            if let task { return task }
            let created = Task { [self] in await run() }; task = created; return created
        }
    }
    func result() async -> Outcome {
        if Task.isCancelled { cancel() }
        return await withTaskCancellationHandler { await sharedTask().value } onCancel: { self.cancel() }
    }
    func cancel() {
        let children = lock.withLock { () -> (NativeOwnedReadProcess?, NativeGitToolLocator.Operation?) in
            cancelled = true
            if cleanupDeadline == nil { cleanupDeadline = .now.advanced(by: .seconds(5)) }
            admission?.cancel(); return (process, locator)
        }
        children.0?.cancel(); children.1?.cancel(); _ = sharedTask()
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
        try lock.withLock {
            guard !cancelled else { throw Failure.cancelled }
            guard ContinuousClock.now < deadline else { throw Failure.timedOut }
        }
        try authorization.actionLiveness.validate()
    }
    private func validate(_ lease: any ProjectRepositoryIndexWriteLease) async throws {
        try check(); try await lease.validate(); try check(); try destination.validate()
    }
    private func run() async -> Outcome {
        do {
            try destination.claim(); ownsDestination = true
            guard let request = authorization.intent.worktree, request.destinationGrantID == destination.id else { throw Failure.invalidRequest }
            let minted = try await service.indexWriteLease(authorization: authorization, owner: self)
            lock.withLock { lease = minted }
            try await minted.claim(); ownsLease = true
            guard minted.selection == selection, minted.intent == intent else { throw Failure.invalidRequest }
            try await validate(minted)
            reservation = try registry.acquire(key: minted.repositoryKey, owner: self)
            contentReservation = try budget.reserve([.init(.activeContentRead)], windowID: authorization.selection.windowID)
            let repository = try repositoryURL(minted)
            try destination.requireDisjoint(from: repository)
            let storage = NativeGitIndexMutationScratch(budget: budget); scratch = storage
            let locations = try storage.allocate(check: check)
            let resolver = try NativeGitToolLocator.Operation(scratch: locations.locator,
                cwdDescriptor: locations.locatorDescriptor, lifetime: self, deadline: deadline)
            lock.withLock { locator = resolver; if cancelled { resolver.cancel() } }
            let result = await resolver.result()
            guard resolver.isSettled else { throw Failure.cleanupIncomplete }
            lock.withLock { locator = nil }
            guard case .ready(let tool) = result else { throw Failure.unavailable }
            let original = try controls(minted)
            let readSandbox = try NativeGitReadSandbox.prepare(tool: tool, repository: repository, scratch: locations.home)
            let config = try await execute(arguments: readSandbox.arguments(for: .configuration),
                tool: tool, repository: repository, home: locations.home, lease: minted)
            _ = try GitRepositoryConfiguration.validateForIndexMutation(config)
            let policy = try NativeGitCommitIdentity.launch(.hookPath, tool: tool, repository: repository,
                scratch: locations.home, home: hooks.policyHome ?? FileManager.default.homeDirectoryForCurrentUser)
            _ = try await execute(arguments: policy.arguments, tool: tool, repository: repository,
                home: locations.home, lease: minted, policyEnvironment: policy.environment)
            let list = try NativeGitWorktreeSnapshot.parse(await command(.list, tool: tool, repository: repository,
                home: locations.home, lease: minted))
            guard try controls(minted) == original else { throw Failure.changed }
            switch request.action {
            case .create:
                guard let branch = request.branch, request.entry == nil else { throw Failure.invalidRequest }
                let checked = try await command(.checkBranch(branch), tool: tool, repository: repository,
                    home: locations.home, lease: minted)
                guard checked == Data((branch + "\n").utf8),
                      !list.entries.contains(where: { $0.id == Data(destination.url.path.utf8) }) else { throw Failure.invalidRequest }
                try destination.requireEmpty()
                guard try controls(minted) == original else { throw Failure.changed }
                try await validate(minted)
                attemptedWrite = true
                _ = try await command(.create(branch: branch), tool: tool, repository: repository,
                                      home: locations.home, lease: minted)
            case .remove:
                guard request.branch == nil, let entry = request.entry, entry.isRemovalCandidate,
                      entry.id == Data(destination.url.path.utf8), list.entries.contains(entry) else { throw Failure.invalidRequest }
                let component = try validateLinkedDestination(repository: repository, lease: minted)
                let observed = try RemovalIndex(git: minted.gitDescriptor, component: component, budget: budget)
                removalIndex = observed
                try observed.prepare(check: check)
                let lockedControls = try controls(minted)
                guard original.matchesOutsideWorktreeRegistry(lockedControls) else { throw Failure.changed }
                let status = try await command(.inspect, tool: tool, repository: repository,
                                               home: locations.home, lease: minted)
                guard status.isEmpty else { throw Failure.dirtyWorktree }
                guard try controls(minted) == lockedControls else { throw Failure.changed }
                try validateLinkedDestination(repository: repository, lease: minted)
                try await validate(minted)
                try observed.revalidate()
                attemptedWrite = true
                _ = try await command(.remove, tool: tool, repository: repository,
                                      home: locations.home, lease: minted, validatesDestinationAfter: false)
            }
            succeeded = true
        } catch {
            failure = (error as? Failure) ?? .unavailable
            if error is NativeGitRepositoryControls.Failure {
                failure = .unsupportedRepository
                diagnostic = "Git worktree metadata is unsupported or changed. Refresh and inspect the repository before trying again."
            }
            if error is ProjectResourceBudget.Failure {
                diagnostic = "Git could not reserve resources for the worktree action. Wait for other project operations to finish, then try again."
            }
            if failure == .dirtyWorktree { diagnostic = "This worktree contains modified, untracked, or ignored files. Nothing was removed." }
            if failure == .unsupportedIndex { diagnostic = "This worktree index uses unsupported flags or cached status data. Nothing was removed." }
            if error is NativeGitIndexLockError { diagnostic = "The worktree index is locked or changed. Wait for the other Git action to finish, then refresh." }
            if let refusal = error as? NativeGitMutationHookPolicy.Refusal { diagnostic = refusal.message }
        }
        lock.withLock {
            finished = true
            if failure != nil && cleanupDeadline == nil { cleanupDeadline = .now.advanced(by: .seconds(5)) }
        }
        if let cleanup = beginCleanup() { _ = await cleanup.value }
        return outcome()
    }

    private func command(_ command: NativeGitWorktreeSandbox.Command, tool: NativeGitToolLocator.Tool,
                         repository: URL, home: URL, lease: any ProjectRepositoryIndexWriteLease,
                         validatesDestinationAfter: Bool = true) async throws -> Data {
        let arguments = try NativeGitWorktreeSandbox.arguments(tool: tool, repository: repository,
                                                               scratch: home, destination: destination, command: command)
        let checkout: Bool?
        switch command {
        case .create: checkout = true
        case .remove: checkout = false
        default: checkout = nil
        }
        return try await execute(arguments: arguments, tool: tool, repository: repository,
            home: home, lease: lease, validatesDestinationAfter: validatesDestinationAfter, checkout: checkout)
    }
    private func execute(arguments: [String], tool: NativeGitToolLocator.Tool, repository: URL,
                         home: URL, lease: any ProjectRepositoryIndexWriteLease,
                         validatesDestinationAfter: Bool = true, checkout: Bool? = nil,
                         policyEnvironment: [String: String]? = nil) async throws -> Data {
        try await validate(lease)
        guard try repositoryURL(lease) == repository else { throw Failure.changed }
        try tool.revalidate()
        if !validatesDestinationAfter { hooks.beforeRemovalAdmission?() }
        let child = try lease.actionLiveness.withAdmission { try lease.serviceLiveness.withAdmission { try lock.withLock { () throws -> NativeOwnedReadProcess in
            guard !cancelled, ContinuousClock.now < deadline else { throw Failure.cancelled }
            if let checkout {
                try NativeGitMutationHookPolicy.refuseActiveHooks(in: lease.gitDescriptor, checkout: checkout, budget: budget)
            }
            try removalIndex?.revalidate()
            let admission = NativeOwnedReadProcess.Admission(deadline: deadline); self.admission = admission
            let child = try NativeOwnedReadProcess.launch(executable: tool.sandboxExecutable, arguments: arguments,
                cwdDescriptor: lease.descriptor, environment: policyEnvironment ?? NativeGitWorktreeSandbox.environment(tool: tool, scratch: home),
                lifetime: self, admission: admission,
                limits: .init(stdoutBytes: 4 * 1_048_576, stderrBytes: 32 * 1024))
            process = child; return child
        } } }
        let result = await child.result()
        let capture: NativeOwnedReadProcess.Capture
        switch result { case .settled(let value), .incomplete(let value): capture = value }
        guard capture.snapshot.cleanup == .settled else { throw Failure.cleanupIncomplete }
        lock.withLock { process = nil; admission = nil }
        try check(); try await lease.validate(); try check()
        if validatesDestinationAfter { try destination.validate() }
        guard capture.snapshot.termination == .exited,
              capture.snapshot.stdoutEOF, capture.snapshot.stderrEOF,
              capture.snapshot.readersClosed, capture.snapshot.process == .confirmed else {
            diagnostic = Self.commandFailureDiagnostic(capture.stderr)
            throw Failure.commandFailed
        }
        if policyEnvironment != nil {
            try NativeGitMutationHookPolicy.validate(capture.stdout, exitCode: capture.exitCode, stderr: capture.stderr)
            return Data()
        }
        guard capture.exitCode == 0 else {
            diagnostic = Self.commandFailureDiagnostic(capture.stderr)
            throw Failure.commandFailed
        }
        return capture.stdout
    }
    static func commandFailureDiagnostic(_ stderr: Data) -> String {
        let message = String(decoding: stderr.prefix(32 * 1024), as: UTF8.self).lowercased()
        if message.contains("permission denied") || message.contains("operation not permitted") {
            return "Git could not access the selected worktree folder. Check folder access, then refresh."
        }
        if message.contains("already exists") { return "That branch or worktree destination already exists. Choose a new branch and an empty folder." }
        if message.contains("locked") { return "The worktree is locked by another Git action. Wait for it to finish, then refresh." }
        if message.contains("modified or untracked") || message.contains("contains modified") {
            return "This worktree contains changes. Nothing was removed."
        }
        return "Git could not finish the worktree action. Refresh and inspect the folder before trying again."
    }

    private func controls(_ lease: any ProjectRepositoryIndexWriteLease) throws -> NativeGitRepositoryControls {
        try NativeGitRepositoryControls.capture(root: lease.descriptor, expectedRoot: authorization.selection.rootIdentity,
                                                budget: budget, check: check)
    }
    private func repositoryURL(_ lease: any ProjectRepositoryIndexWriteLease) throws -> URL {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(lease.descriptor, F_GETPATH, &path) == 0 else { throw Failure.changed }
        let url = URL(fileURLWithPath: String(cString: path), isDirectory: true)
        try NativeGitReadSandbox.validateDirectory(url)
        var named = stat()
        guard lstat(url.path, &named) == 0,
              try ProjectDescriptorIdentity(metadata: named).fileIdentity == authorization.selection.rootIdentity else { throw Failure.changed }
        return url
    }
    @discardableResult
    private func validateLinkedDestination(repository: URL, lease: any ProjectRepositoryIndexWriteLease) throws -> String {
        let gitfile = try readControl(".git", parent: destination.descriptor)
        let prefix = Data(("gitdir: " + repository.appendingPathComponent(".git/worktrees").path + "/").utf8)
        guard gitfile.starts(with: prefix), gitfile.last == 10 else { throw Failure.changed }
        let name = Data(gitfile.dropFirst(prefix.count).dropLast())
        guard !name.isEmpty, !name.contains(47), !name.contains(0),
              let component = String(data: name, encoding: .utf8), component != ".", component != ".." else { throw Failure.changed }
        let slot = try budget.reserve([.init(.fileDescriptor, 2)]); defer { slot.release() }
        let worktrees = openat(lease.gitDescriptor, "worktrees", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard worktrees >= 0 else { throw Failure.changed }; defer { Darwin.close(worktrees) }
        let admin = openat(worktrees, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard admin >= 0 else { throw Failure.changed }; defer { Darwin.close(admin) }
        guard try readControl("gitdir", parent: admin) == Data((destination.url.path + "/.git\n").utf8),
              try readControl("commondir", parent: admin) == Data("../..\n".utf8) else { throw Failure.changed }
        return component
    }
    private func readControl(_ name: String, parent: Int32) throws -> Data {
        let slot = try budget.reserve([.init(.fileDescriptor)]); defer { slot.release() }
        let fd = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw Failure.changed }; defer { Darwin.close(fd) }
        var before = stat(), after = stat()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
              before.st_nlink == 1, before.st_size > 0, before.st_size <= 4096 else { throw Failure.changed }
        var bytes = [UInt8](repeating: 0, count: Int(before.st_size))
        let amount = bytes.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, 0) }
        guard amount == bytes.count, fstatat(parent, name, &after, AT_SYMLINK_NOFOLLOW) == 0,
              try ProjectContentMetadata(before) == ProjectContentMetadata(after) else { throw Failure.changed }
        return Data(bytes)
    }
    /// Cooperating Git writers cannot replace the linked index between its
    /// independent flag validation and the original remove child's settlement.
    private final class RemovalIndex {
        private let git: Int32
        private let component: String
        private let registry: Int32
        private let admin: Int32
        private let registryIdentity: ProjectDescriptorIdentity
        private let adminIdentity: ProjectDescriptorIdentity
        private let budget: ProjectResourceBudget
        private let slots: ProjectResourceBudget.Reservation
        private var index: Int32 = -1
        private var indexMetadata: ProjectContentMetadata?
        private var indexLock: NativeGitIndexLock?
        private var prepared: NativeGitIndexLock.Prepared?
        private var closed = false

        init(git: Int32, component: String, budget: ProjectResourceBudget) throws {
            self.git = git; self.component = component; self.budget = budget
            slots = try budget.reserve([.init(.fileDescriptor, 3)])
            let registry = openat(git, "worktrees", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard registry >= 0 else { slots.release(); throw Failure.changed }
            let admin = openat(registry, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard admin >= 0 else { Darwin.close(registry); slots.release(); throw Failure.changed }
            do {
                registryIdentity = try ProjectDescriptorIdentity.read(registry)
                adminIdentity = try ProjectDescriptorIdentity.read(admin)
            } catch { Darwin.close(admin); Darwin.close(registry); slots.release(); throw error }
            self.registry = registry; self.admin = admin
        }

        func prepare(check: () throws -> Void) throws {
            try check()
            indexLock = try NativeGitIndexLock.acquire(parent: admin, expectedParent: adminIdentity, budget: budget)
            index = openat(admin, "index", O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard index >= 0 else { throw Failure.unsupportedIndex }
            let initial = try metadata(index)
            guard initial.identity.fileType == S_IFREG, initial.linkCount == 1,
                  initial.flags & UInt32(SF_DATALESS) == 0,
                  initial.byteCount >= 32, initial.byteCount <= GitIndexValidation.maximumBytes else { throw Failure.unsupportedIndex }
            indexMetadata = initial
            var bytes = Data(), offset = 0, buffer = [UInt8](repeating: 0, count: 65_536)
            while offset < initial.byteCount {
                try check()
                let count = min(buffer.count, Int(initial.byteCount) - offset)
                let read = buffer.withUnsafeMutableBytes { pread(index, $0.baseAddress, count, off_t(offset)) }
                guard read == count else { throw Failure.changed }
                bytes.append(contentsOf: buffer.prefix(read)); offset += read
            }
            guard try metadata(index) == initial, try named("index", in: admin) == initial else { throw Failure.changed }
            do {
                let projection = try GitIndexValidation.project(bytes, check: check)
                let safeExtensions = Set(["TREE", "REUC", "EOIE", "IEOT"].map { Data($0.utf8) })
                guard !projection.summary.hasConflicts, !projection.summary.hasIntentToAdd,
                      projection.entries.allSatisfy({ !$0.assumeValid && !$0.intentToAdd && $0.stage == 0 }),
                      projection.extensions.allSatisfy({ safeExtensions.contains($0.signature) }) else { throw Failure.unsupportedIndex }
            } catch let error as Failure { throw error }
              catch is GitIndexValidation.Rejection { throw Failure.unsupportedIndex }
            prepared = try indexLock!.prepare(candidate: bytes, check: check)
            try revalidate()
        }

        /// Metadata only: safe inside the bounded child-admission section.
        func revalidate() throws {
            guard !closed, let initial = indexMetadata, let prepared,
                  try ProjectDescriptorIdentity.read(registry) == registryIdentity,
                  try ProjectDescriptorIdentity.read(admin) == adminIdentity,
                  try named("worktrees", in: git).identity == registryIdentity,
                  try named(component, in: registry).identity == adminIdentity,
                  try metadata(index) == initial, try named("index", in: admin) == initial else { throw Failure.changed }
            let heldLock = try named("index.lock", in: admin)
            guard heldLock.identity == prepared.identity, heldLock.linkCount == 1,
                  heldLock.byteCount == prepared.byteCount else { throw Failure.changed }
        }

        func closeAfterDrain(removed: Bool) -> Bool {
            guard !closed else { return true }; closed = true
            let cleanup = indexLock?.closeAfterDrain()
            // Successful worktree removal consumes its complete administrative
            // directory, including this owned cooperative lock. Never unlink a replacement.
            var value = stat()
            let consumed = removed && fstat(admin, &value) == 0 && value.st_nlink == 0
            if index >= 0 { Darwin.close(index) }
            Darwin.close(admin); Darwin.close(registry); slots.release()
            return cleanup != .retainedForInspection || consumed
        }

        private func metadata(_ descriptor: Int32) throws -> ProjectContentMetadata {
            var value = stat()
            guard fstat(descriptor, &value) == 0 else { throw Failure.changed }
            return try ProjectContentMetadata(value)
        }
        private func named(_ name: String, in descriptor: Int32) throws -> ProjectContentMetadata {
            var value = stat()
            guard fstatat(descriptor, name, &value, AT_SYMLINK_NOFOLLOW) == 0 else { throw Failure.changed }
            return try ProjectContentMetadata(value)
        }
    }

    private func beginCleanup() -> Task<Bool, Never>? {
        lock.withLock {
            if let cleanupTask { return cleanupTask }
            guard finished, locator == nil || locator!.isSettled,
                  process == nil || process!.snapshot.cleanup == .settled else { return nil }
            process = nil; admission = nil; locator = nil
            let created = Task { [self] in
                if let removalIndex {
                    if !removalIndex.closeAfterDrain(removed: succeeded) { lock.withLock { cleanupNeedsInspection = true } }
                    self.removalIndex = nil
                }
                if ownsLease { await lease?.closeAfterDrain() }
                if ownsDestination { destination.closeAfterDrain() }
                // Exact scratch cleanup may retain evidence, but descriptors are closed.
                _ = scratch?.closeAfterDrain()
                scratch = nil; contentReservation?.release(); contentReservation = nil
                await MainActor.run { self.actionScope = nil }
                lock.withLock { settled = true }
                if let reservation { _ = registry.release(reservation) }
                return true
            }
            cleanupTask = created; return created
        }
    }
}
