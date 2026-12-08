import CryptoKit
import Darwin
import Foundation
import FusionCore

/// One explicit staged-only commit. Hooks run in a private same-branch Git
/// snapshot; the live repository is read-only until verified object import and
/// exact-old-OID ref publication. Register and retain through actual drain.
final class NativeGitCommitOperation: NativeGitIndexMutationOperating, @unchecked Sendable {
    typealias Outcome = NativeGitIndexMutationOperation.Outcome
    typealias Failure = NativeGitIndexMutationOperation.Failure
    enum Phase: Sendable { case claiming, preparing, hooks, importing, publishing, cleaning }
    struct TestHooks: Sendable {
        var checkpoint: (@Sendable (Phase) -> Void)?
        var identityHome: URL?
#if DEBUG && !FUSION_RELEASE_BUILD
        /// Synthetic identity only for isolated fixture probes; never changes policy queries.
        var identityProbeEnvironment: [String: String]?
#endif
    }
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
    private let hooks: TestHooks
    private let lock = NSLock()
    private var task: Task<Outcome, Never>?
    private var cleanupTask: Task<Bool, Never>?
    private var cancelled = false, owned = false, finished = false, settled = false
    private var cleanupDeadline: ContinuousClock.Instant?
    private var lease: (any ProjectRepositoryIndexWriteLease)?
    private var reservation: NativeGitRepositoryWriterRegistry.Reservation?
    private var locator: NativeGitToolLocator.Operation?
    private var child: NativeOwnedReadProcess?
    private var admission: NativeOwnedReadProcess.Admission?
    private var storage: NativeGitIndexMutationScratch?
    private var scratch: NativeGitCommitScratch?
    private var indexLock: NativeGitIndexLock?
    private var contentSlot: ProjectResourceBudget.Reservation?
    private var failure: Failure?
    private var diagnostic: String?
    private var commitHash: String?
    private var publicationAdmitted = false
    private var needsInspection = false

    init(authorization: ProjectRepositoryIndexAuthorization, actionScope: ProjectRepositoryIndexActionScope,
         service: any ProjectRepositoryIndexWriteServing,
         registry: NativeGitRepositoryWriterRegistry = .shared,
         operationID: UUID = UUID(), generation: UUID = UUID(),
         deadline: ContinuousClock.Instant = .now.advanced(by: .seconds(30)),
         budget: ProjectResourceBudget, hooksForTesting: TestHooks = .init()) {
        self.authorization = authorization; self.actionScope = actionScope; self.service = service
        self.registry = registry; self.operationID = operationID; self.generation = generation
        selection = authorization.selection; intent = authorization.intent
        self.deadline = deadline; self.budget = budget; hooks = hooksForTesting
    }
    var isSettled: Bool { lock.withLock { settled } }
    var latestOutcome: Outcome? { lock.withLock { finished ? outcomeLocked() : nil } }
    private func outcomeLocked() -> Outcome {
        Outcome(operationID: operationID, generation: generation, selection: selection, intent: intent,
            index: .notCommitted, blob: nil, failure: failure,
            needsInspection: needsInspection || !settled, isSettled: settled,
            commitHash: commitHash, diagnostic: diagnostic)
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
    private func validate(_ lease: any ProjectRepositoryIndexWriteLease) async throws {
        try check()
        do { try await lease.validate() } catch { throw Failure.accessRevoked }
        try check()
    }
    private func run() async -> Outcome {
        do {
            hooks.checkpoint?(.claiming)
            let held = try await service.indexWriteLease(authorization: authorization, owner: self)
            lock.withLock { lease = held }
            do { try await held.claim() } catch { throw Failure.leaseNotOwned }
            lock.withLock { owned = true }
            try await validate(held)
            guard held.selection == selection, held.intent == intent, intent.action == .commit,
                  let request = intent.commit else { throw Failure.staleSelection }
            guard !request.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure.emptyMessage }
            guard !request.message.utf8.contains(0), request.message.utf8.count <= NativeGitCommitRequest.maximumMessageBytes else { throw Failure.tooLarge }
            reservation = try registry.acquire(key: held.repositoryKey, owner: self)
            contentSlot = try budget.reserve([.init(.activeContentRead)], windowID: selection.windowID)
            let repository = try repositoryPath(held)
            let privateStorage = NativeGitIndexMutationScratch(budget: budget); storage = privateStorage
            let locations = try privateStorage.allocate(check: check)
            let resolver = try NativeGitToolLocator.Operation(scratch: locations.locator,
                cwdDescriptor: locations.locatorDescriptor, lifetime: self, deadline: deadline)
            lock.withLock { locator = resolver; if cancelled { resolver.cancel() } }
            let resolved = await resolver.result()
            guard resolver.isSettled else { throw Failure.cleanupIncomplete }
            lock.withLock { locator = nil }
            guard case .ready(let tool) = resolved else { throw Failure.unsupportedTool }
            let prepared = NativeGitCommitScratch(budget: budget, storage: privateStorage, locations: locations)
            scratch = prepared
            try await transact(held, request: request, repository: repository, scratch: prepared, tool: tool)
        } catch {
            lock.withLock {
                failure = map(error)
                if let refusal = error as? NativeGitCommitIdentity.Refusal { diagnostic = refusal.message }
                if publicationAdmitted && commitHash == nil { needsInspection = true }
            }
        }
        lock.withLock { finished = true }
        if let cleanup = beginCleanup() { _ = await cleanup.value }
        return lock.withLock { outcomeLocked() }
    }

    private func transact(_ lease: any ProjectRepositoryIndexWriteLease, request: NativeGitCommitRequest,
                          repository: URL, scratch: NativeGitCommitScratch, tool: NativeGitToolLocator.Tool) async throws {
        hooks.checkpoint?(.preparing)
        try await validate(lease)
        guard let branchData = request.branch, let branch = String(data: branchData, encoding: .utf8),
              Data(branch.utf8) == branchData, Self.validBranch(branch) else { throw Failure.unsupportedRepository }
        let old: String
        switch request.head { case .unborn: old = ""; case .commit(let oid): old = try Self.oid(Data((oid + "\n").utf8)) }
        let original = try capture(lease)
        guard let index = original.indexBytes, Data(SHA256.hash(data: index)) == request.indexSHA256 else { throw Failure.repositoryChanged }
        _ = try GitIndexValidation.validate(index, check: check)
        let readSandbox = try NativeGitReadSandbox.prepare(tool: tool, repository: repository,
            scratch: scratch.locations.home, layout: lease.linkedLayout)
        let config = try await read(.configuration, description: readSandbox, lease: lease)
        try GitRepositoryConfiguration.validate(config)
        let status = try GitStatusParser.parse(await read(.status, description: readSandbox, lease: lease))
        guard status.head == request.head, status.branch == request.branch else { throw Failure.repositoryChanged }
        guard status.entries.allSatisfy({ [.ordinary, .untracked, .renamed, .copied].contains($0.kind) }),
              status.entries.allSatisfy({ $0.submodule == nil || $0.submodule == "N..." }) else { throw Failure.unsupportedRepository }
        guard status.entries.contains(where: { $0.indexStatus != nil && $0.indexStatus != 46 }) else { throw Failure.emptyIndex }
        try requireIdleRepository(lease)
        if original.controls.hasWorktreeRegistry {
            let worktrees = try NativeGitWorktreeSnapshot.parse(await read(.worktrees, description: readSandbox, lease: lease))
            let ref = Data(("refs/heads/" + branch).utf8)
            let matching = worktrees.entries.filter { $0.branch == ref }
            guard matching.count == 1, matching.first?.id == Data(repository.path.utf8) else {
                throw Failure.unsupportedRepository
            }
        }
        let identity = try await resolveIdentity(lease, repository: repository, scratch: scratch, tool: tool)
        guard try capture(lease).controls == original.controls else { throw Failure.repositoryChanged }
        indexLock = try NativeGitIndexLock.acquire(parent: lease.gitDescriptor,
            expectedParent: ProjectDescriptorIdentity.read(lease.gitDescriptor), budget: budget)
        let baseline = try capture(lease)
        guard baseline.indexBytes == index,
              try baseline.controls.indexMutationBaseline() == original.controls.indexMutationBaseline() else { throw Failure.repositoryChanged }
        let expectedHead = Data(("ref: refs/heads/" + branch + "\n").utf8)
        guard try file("HEAD", in: lease.gitDescriptor, limit: 4096) == expectedHead else { throw Failure.repositoryChanged }
        try scratch.prepare(index: index, head: old, branch: branch,
            objects: (lease.linkedLayout?.commonDirectory ?? repository.appendingPathComponent(".git"))
                .appendingPathComponent("objects"), check: check)
        try requireUnchanged(lease, baseline: baseline.controls, index: index, head: expectedHead)
        let messageFile = try scratch.replaceInput(Data(request.message.utf8))
        let initialTree = try Self.oid(await snapshot(["write-tree"], lease: lease, tool: tool, repository: repository, scratch: scratch))
        hooks.checkpoint?(.hooks)
        _ = try await snapshot(["commit", "--file", messageFile.path, "--cleanup=verbatim"],
            lease: lease, tool: tool, repository: repository, scratch: scratch, allowsOutput: true,
            identity: identity)
        let new = try Self.oid(await snapshot(["rev-parse", "--verify", "HEAD"], lease: lease, tool: tool, repository: repository, scratch: scratch))
        let committed = try await snapshot(["cat-file", "commit", new], lease: lease, tool: tool, repository: repository, scratch: scratch)
        try Self.validateCommit(committed, tree: initialTree, parent: old)
        guard new != old else { throw Failure.commandFailed }
        let scratchHead = try scratch.readHead()
        guard scratchHead == expectedHead else { throw Failure.repositoryChanged }
        try await validate(lease)
        try requireUnchanged(lease, baseline: baseline.controls, index: index, head: expectedHead)
        hooks.checkpoint?(.importing)
        var totalBytes = 0
        for object in try scratch.objectIDs() {
            try check()
            let typeBytes = try await snapshot(["cat-file", "-t", object], lease: lease, tool: tool, repository: repository, scratch: scratch)
            guard let type = String(data: typeBytes, encoding: .utf8), ["tree\n", "commit\n"].contains(type) else { throw Failure.unsupportedRepository }
            let kind = String(type.dropLast())
            let bytes = try await snapshot(["cat-file", kind, object], lease: lease, tool: tool, repository: repository, scratch: scratch)
            totalBytes += bytes.count; guard totalBytes <= 16 * 1_048_576 else { throw Failure.tooLarge }
            let framed = Data((kind + " " + String(bytes.count) + "\0").utf8) + bytes
            guard Self.hex(Data(Insecure.SHA1.hash(data: framed))) == object else { throw Failure.malformedResponse }
            let input = try scratch.replaceInput(bytes)
            let arguments = try NativeGitCommitSandbox.publicationArguments(tool: tool, repository: repository,
                scratch: scratch.locations.home, kind: .object,
                gitArguments: ["hash-object", "-w", "--no-filters", "-t", kind, "--", input.path], layout: lease.linkedLayout)
            let result = try await execute(tool: tool, arguments: arguments,
                environment: NativeGitReadSandbox.environment(scratch: scratch.locations.home, layout: lease.linkedLayout), lease: lease)
            guard try Self.oid(result) == object else { throw Failure.malformedResponse }
        }
        try await validate(lease)
        try requireUnchanged(lease, baseline: baseline.controls, index: index, head: expectedHead)
        hooks.checkpoint?(.publishing)
        let arguments = try NativeGitCommitSandbox.publicationArguments(tool: tool, repository: repository,
            scratch: scratch.locations.home, kind: .reference,
            gitArguments: ["update-ref", "--no-deref", "--create-reflog", "-m", "commit: " + String(request.message.prefix(200)).replacingOccurrences(of: "\n", with: " "),
                "refs/heads/" + branch, new, old.isEmpty ? String(repeating: "0", count: 40) : old], layout: lease.linkedLayout)
        _ = try await execute(tool: tool, arguments: arguments,
            environment: NativeGitReadSandbox.environment(scratch: scratch.locations.home, layout: lease.linkedLayout),
            lease: lease, publication: new, expectedHead: expectedHead)
    }

    private func requireUnchanged(_ lease: any ProjectRepositoryIndexWriteLease,
                                  baseline: NativeGitRepositoryControls, index: Data, head: Data) throws {
        try check(); try requireIdleRepository(lease)
        let current = try capture(lease)
        guard current.indexBytes == index,
              try current.controls.indexMutationBaseline() == baseline.indexMutationBaseline(),
              try file("HEAD", in: lease.gitDescriptor, limit: 4096) == head else { throw Failure.repositoryChanged }
    }
    private func capture(_ lease: any ProjectRepositoryIndexWriteLease) throws -> NativeGitRepositoryControls.Capture {
        let value = try NativeGitRepositoryControls.captureIncludingIndex(root: lease.descriptor,
            expectedRoot: selection.rootIdentity, budget: budget, layout: lease.linkedLayout, check: check)
        guard value.gitIdentity == (try ProjectDescriptorIdentity.read(lease.gitDescriptor)) else { throw Failure.repositoryChanged }
        return value
    }
    private func requireIdleRepository(_ lease: any ProjectRepositoryIndexWriteLease) throws {
        for name in ["MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "REBASE_HEAD", "rebase-merge", "rebase-apply", "sequencer", "BISECT_LOG"] {
            var value = stat()
            guard fstatat(lease.gitDescriptor, name, &value, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else { throw Failure.unsupportedRepository }
        }
    }
    private func read(_ command: NativeGitReadSandbox.Command, description: NativeGitReadSandbox.Description,
                      lease: any ProjectRepositoryIndexWriteLease) async throws -> Data {
        try await execute(executable: description.executable, arguments: description.arguments(for: command),
            environment: description.environment, lease: lease)
    }
    private func resolveIdentity(_ lease: any ProjectRepositoryIndexWriteLease, repository: URL,
                                 scratch: NativeGitCommitScratch, tool: NativeGitToolLocator.Tool) async throws -> [String: String] {
        let home = hooks.identityHome ?? FileManager.default.homeDirectoryForCurrentUser
        func probe(_ query: NativeGitCommitIdentity.Query) async throws -> Data {
            let child = try NativeGitCommitIdentity.launch(query, tool: tool, repository: repository,
                scratch: scratch.locations.home, home: home, layout: lease.linkedLayout)
            var environment = child.environment
#if DEBUG && !FUSION_RELEASE_BUILD
            if let synthetic = hooks.identityProbeEnvironment {
                let fields: Set<String> = ["GIT_AUTHOR_NAME", "GIT_AUTHOR_EMAIL", "GIT_COMMITTER_NAME", "GIT_COMMITTER_EMAIL"]
                guard hooks.identityHome != nil, Set(synthetic.keys) == fields else {
                    throw NativeGitCommitIdentity.Refusal.identity
                }
                switch query {
                case .author, .committer:
                    environment.merge(synthetic) { _, supplied in supplied }
                case .policy, .hookPath:
                    break
                }
            }
#endif
            return try await execute(executable: tool.sandboxExecutable, arguments: child.arguments,
                environment: environment, lease: lease, identityProbe: query)
        }
        try NativeGitCommitIdentity.validatePolicy(await probe(.policy))
        let author = try NativeGitCommitIdentity.identity(await probe(.author), kind: "AUTHOR")
        let committer = try NativeGitCommitIdentity.identity(await probe(.committer), kind: "COMMITTER")
        try NativeGitCommitIdentity.validatePolicy(await probe(.policy))
        return author.merging(committer) { previous, _ in previous }
    }
    private func snapshot(_ command: [String], lease: any ProjectRepositoryIndexWriteLease,
                          tool: NativeGitToolLocator.Tool, repository: URL, scratch: NativeGitCommitScratch,
                          allowsOutput: Bool = false, identity: [String: String] = [:]) async throws -> Data {
        var common = NativeGitReadSandbox.commonArguments(repository: repository)
        common[0] = "--git-dir=" + scratch.repository.appendingPathComponent(".git").path
        let hookDirectory = (lease.linkedLayout?.commonDirectory ?? repository.appendingPathComponent(".git"))
            .appendingPathComponent("hooks")
        common += ["-c", "core.hooksPath=" + hookDirectory.path,
                   "-c", "user.useConfigOnly=true", "-c", "commit.gpgsign=false", "-c", "core.logAllRefUpdates=true"]
        let arguments = try NativeGitCommitSandbox.arguments(tool: tool, repository: repository,
            scratch: scratch.locations.home, gitArguments: common + command, layout: lease.linkedLayout)
        let environment = NativeGitReadSandbox.environment(scratch: scratch.locations.home)
            .merging(identity) { previous, _ in previous }
        return try await execute(tool: tool, arguments: arguments,
            environment: environment, lease: lease,
            allowsOutput: allowsOutput)
    }
    private func execute(tool: NativeGitToolLocator.Tool, arguments: [String], environment: [String: String],
                         lease: any ProjectRepositoryIndexWriteLease, allowsOutput: Bool = false,
                         publication: String? = nil, expectedHead: Data? = nil) async throws -> Data {
        try tool.revalidate()
        return try await execute(executable: tool.sandboxExecutable, arguments: arguments,
            environment: environment, lease: lease, allowsOutput: allowsOutput, publication: publication, expectedHead: expectedHead)
    }
    private func execute(executable: URL, arguments: [String], environment: [String: String],
                         lease: any ProjectRepositoryIndexWriteLease, allowsOutput: Bool = false,
                         publication: String? = nil, expectedHead: Data? = nil,
                         identityProbe: NativeGitCommitIdentity.Query? = nil) async throws -> Data {
        try await validate(lease)
        if let expectedHead {
            guard try file("HEAD", in: lease.gitDescriptor, limit: 4096) == expectedHead else { throw Failure.repositoryChanged }
        }
        // shortcut: symbolic-ref can race this check; upgrade to a reviewed native ref transaction for atomic HEAD binding.
        // CAS always targets the captured branch, never newer HEAD.
        let launch = { () throws -> NativeOwnedReadProcess in
            try self.lock.withLock {
                guard !self.cancelled, ContinuousClock.now < self.deadline, self.child == nil else { throw Failure.cancelled }
                let gate = NativeOwnedReadProcess.Admission(deadline: self.deadline); self.admission = gate
                let owner = try NativeOwnedReadProcess.launch(executable: executable, arguments: arguments,
                    cwdDescriptor: lease.descriptor, environment: environment, lifetime: self, admission: gate)
                self.child = owner
                if publication != nil { self.publicationAdmitted = true }
                return owner
            }
        }
        let process = try lease.actionLiveness.withAdmission { try lease.serviceLiveness.withAdmission(launch) }
        let response = await process.result()
        let capture: NativeOwnedReadProcess.Capture
        switch response { case .settled(let value), .incomplete(let value): capture = value }
        guard capture.snapshot.cleanup == .settled else { throw Failure.cleanupIncomplete }
        lock.withLock { child = nil; admission = nil }
        let complete = capture.snapshot.termination == .exited && capture.snapshot.stdoutEOF &&
            capture.snapshot.stderrEOF && capture.snapshot.readersClosed && capture.snapshot.process == .confirmed
        // Capture the irreversible receipt before cancellation/selection checks.
        if complete, capture.exitCode == 0, let publication { lock.withLock { commitHash = publication } }
        if identityProbe == nil, !capture.stderr.isEmpty || (!complete || capture.exitCode != 0) {
            var text = String(decoding: capture.stderr + (allowsOutput ? capture.stdout : Data()), as: UTF8.self)
            let fields = ["GIT_AUTHOR_NAME", "GIT_AUTHOR_EMAIL", "GIT_COMMITTER_NAME", "GIT_COMMITTER_EMAIL"]
            for value in Set(fields.compactMap { environment[$0] }).sorted(by: { $0.count > $1.count }) {
                text = text.replacingOccurrences(of: value, with: "[identity withheld]")
            }
            if !text.isEmpty { lock.withLock { diagnostic = String(text.prefix(8192)) } }
        }
        guard complete else {
            switch capture.snapshot.termination { case .cancelled: throw Failure.cancelled; case .timedOut: throw Failure.timedOut; case .outputLimit: throw Failure.tooLarge; default: throw Failure.commandFailed }
        }
        if let identityProbe {
            if case .policy = identityProbe, capture.exitCode == 1, capture.stderr.isEmpty, capture.stdout.isEmpty {
                return Data()
            }
            guard capture.exitCode == 0, capture.stderr.isEmpty else {
                if case .policy = identityProbe { throw NativeGitCommitIdentity.Refusal.configuration }
                throw NativeGitCommitIdentity.Refusal.identity
            }
        }
        guard capture.exitCode == 0 else { throw allowsOutput ? Failure.hookFailed : Failure.commandFailed }
        guard allowsOutput || capture.stderr.isEmpty else { throw Failure.commandFailed }
        try await validate(lease)
        return capture.stdout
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
        hooks.checkpoint?(.cleaning)
        var inspect = lock.withLock { needsInspection }
        if let indexLock, indexLock.closeAfterDrain() == .retainedForInspection { inspect = true }
        if let scratch { if !scratch.closeAfterDrain() { inspect = true } }
        else if let storage, storage.closeAfterDrain() != .removed { inspect = true }
        if owned, let lease { await lease.closeAfterDrain() }
        contentSlot?.release(); contentSlot = nil
        let held = lock.withLock { () -> NativeGitRepositoryWriterRegistry.Reservation? in
            needsInspection = inspect; owned = false; settled = true
            scratch = nil; storage = nil; indexLock = nil; lease = nil; actionScope = nil
            return reservation
        }
        if let held { _ = registry.release(held) }
        return true
    }
    private func repositoryPath(_ lease: any ProjectRepositoryIndexWriteLease) throws -> URL {
        try check()
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(lease.descriptor, F_GETPATH, &path) == 0 else { throw Failure.unavailable }
        let url = URL(fileURLWithPath: String(cString: path), isDirectory: true)
        try NativeGitReadSandbox.validateDirectory(url)
        var named = stat()
        guard lstat(url.path, &named) == 0,
              try ProjectDescriptorIdentity(metadata: named).fileIdentity == selection.rootIdentity else { throw Failure.repositoryChanged }
        return url
    }
    private func file(_ name: String, in parent: Int32, limit: Int) throws -> Data {
        let slot = try budget.reserve([.init(.fileDescriptor)]); defer { slot.release() }
        let fd = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.unavailable }; defer { close(fd) }
        var before = stat(), after = stat(), named = stat()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG, before.st_nlink == 1,
              before.st_size >= 0, before.st_size <= limit else { throw Failure.unsupportedRepository }
        var bytes = Data(count: Int(before.st_size)), offset = 0
        while offset < bytes.count {
            try check()
            let amount = bytes.withUnsafeMutableBytes { pread(fd, $0.baseAddress!.advanced(by: offset), $0.count - offset, off_t(offset)) }
            guard amount > 0 else { throw Failure.unavailable }; offset += amount
        }
        guard fstat(fd, &after) == 0, fstatat(parent, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
              try ProjectContentMetadata(before) == ProjectContentMetadata(after),
              try ProjectContentMetadata(after) == ProjectContentMetadata(named) else { throw Failure.repositoryChanged }
        return bytes
    }
    static func validateCommit(_ bytes: Data, tree: String, parent: String) throws {
        guard let headerEnd = bytes.range(of: Data("\n\n".utf8)), headerEnd.lowerBound < 65_536,
              let header = String(data: bytes[..<headerEnd.lowerBound], encoding: .utf8) else { throw Failure.malformedResponse }
        let lines = header.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.first == "tree " + tree,
              lines.filter({ $0.hasPrefix("parent ") }).map(String.init) == (parent.isEmpty ? [] : ["parent " + parent]) else { throw Failure.repositoryChanged }
    }
    static func validBranch(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf8.count <= 1024 else { return false }
        return name.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { component in
            !component.isEmpty && !component.hasPrefix(".") && !component.hasSuffix(".") &&
                !component.hasSuffix(".lock") && !component.contains("..") &&
                component.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0) }
        }
    }
    private static func oid(_ data: Data) throws -> String {
        guard data.count == 41, data.last == 10, data.dropLast().allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { throw Failure.malformedResponse }
        return String(decoding: data.dropLast(), as: UTF8.self)
    }
    private static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
    private func map(_ error: Error) -> Failure {
        if let failure = error as? Failure { return failure }
        if let refusal = error as? NativeGitCommitIdentity.Refusal {
            if case .identity = refusal { return .hookFailed }
            return .unsupportedRepository
        }
        if error is CancellationError { return .cancelled }
        if let value = error as? NativeGitIndexLockError { return value == .busy ? .indexLocked : .repositoryChanged }
        if error is NativeGitRepositoryWriterRegistry.Failure { return .busy }
        if error is ProjectAccessError { return .accessRevoked }
        return .unsupportedRepository
    }
}
