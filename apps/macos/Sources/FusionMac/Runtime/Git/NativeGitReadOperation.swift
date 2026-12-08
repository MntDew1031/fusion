import Darwin
import Foundation
import FusionCore

protocol NativeGitReadOperating: Sendable {
    var operationID: UUID { get }
    var generation: UUID { get }
    var selection: ProjectSelectionContext { get }
    var isSettled: Bool { get }
    func result() async -> NativeGitReadOperation.Outcome
    func cancel()
    func drain() async -> Bool
}

/// Register before result(), and keep unresolved owners visible to project/quit
/// cleanup. No URL grants authority: the one successful native lease claim does.
/// This is an observation, not an atomic snapshot or mutation authorization.
final class NativeGitReadOperation: NativeGitReadOperating, @unchecked Sendable {
    enum Failure: Error, Equatable, Sendable {
        case cancelled, timedOut, leaseNotOwned, accessRevoked, notRepository
        case linkedWorktreeGitfile, unsupportedRepository, repositoryChanged, unavailable, tooLarge
        case unsupportedTool, commandFailed, malformedResponse, ownershipUnknown, cleanupFailed
    }
    struct Receipt: Sendable {
        let operationID: UUID
        let generation: UUID
        let selection: ProjectSelectionContext
        let status: GitStatusSnapshot
        var indexSHA256: Data? = nil
        var recognizedRecoveryPaths: Set<Data> = []
    }
    enum PreviewPayload: Equatable, Sendable {
        case text(GitSelectedDiffText), binary, nonText, tooLarge, metadataOnly
    }
    struct PreviewReceipt: Equatable, Sendable {
        let operationID: UUID
        let generation: UUID
        let selection: ProjectSelectionContext
        let anchor: NativeGitPreviewSelection
        let payload: PreviewPayload
        var mutationBinding: NativeGitPreviewMutationBinding? = nil
    }
    struct BranchReceipt: Sendable {
        let operationID: UUID
        let generation: UUID
        let selection: ProjectSelectionContext
        let status: GitStatusSnapshot
        let branches: [NativeGitBranchHistory.Branch]
    }
    struct HistoryReceipt: Sendable {
        let operationID: UUID
        let generation: UUID
        let selection: ProjectSelectionContext
        let status: GitStatusSnapshot
        let skip: Int
        let commits: [NativeGitBranchHistory.Commit]
    }
    struct CommitFilesReceipt: Sendable {
        let operationID: UUID
        let generation: UUID
        let selection: ProjectSelectionContext
        let status: GitStatusSnapshot
        let oid: String
        let files: [NativeGitBranchHistory.ChangedFile]
    }
    struct CommitDiffReceipt: Sendable {
        let operationID: UUID
        let generation: UUID
        let selection: ProjectSelectionContext
        let status: GitStatusSnapshot
        let oid: String
        let path: Data
        let payload: PreviewPayload
    }
    struct WorktreeReceipt: Sendable {
        let operationID: UUID
        let generation: UUID
        let selection: ProjectSelectionContext
        let status: GitStatusSnapshot
        let worktrees: NativeGitWorktreeSnapshot
    }
    enum Outcome: Sendable {
        case ready(Receipt), previewReady(PreviewReceipt), branchesReady(BranchReceipt)
        case historyReady(HistoryReceipt), commitFilesReady(CommitFilesReceipt)
        case commitDiffReady(CommitDiffReceipt), worktreesReady(WorktreeReceipt)
        case failed(Failure), cleanupIncomplete(Failure)
    }
    enum Phase: Sendable, Equatable {
        case notStarted, claiming, locating, controls, configuration, status, validating, cleaning, settled
        case observingFile, summary, patch, revalidatingStatus
    }
    struct Snapshot: Sendable {
        let phase: Phase
        let cancelled: Bool
        let ownsLease: Bool
        let isSettled: Bool
    }
    /// Internal deterministic gates; production callers omit these. They cannot
    /// replace tool identity, argv, environment, authority or capture results.
    struct TestHooks: Sendable {
        var checkpoint: (@Sendable (Phase) -> Void)?
        var scratchCreated: (@Sendable (URL) -> Void)?
        var process: NativeOwnedReadProcess.TestHooks?
        var unscopedLinkedFixture = false
    }

    let operationID: UUID
    let generation: UUID
    let selection: ProjectSelectionContext
    let request: NativeGitReadRequest
    private let lease: any ProjectRepositoryReadLease
    private let deadline: ContinuousClock.Instant
    private let budget: ProjectResourceBudget
    private let hooks: TestHooks
    private let linkedPrimaryURL: URL?
    private var layout: NativeGitRepositoryLayout?
    private let lock = NSLock()
    private var task: Task<Outcome, Never>?
    private var cleanupTask: Task<Bool, Never>?
    private var cancelled = false
    private var owned = false
    private var workFinished = false
    private var settled = false
    private var phase = Phase.notStarted
    private var cleanupDeadline: ContinuousClock.Instant?
    private var process: NativeOwnedReadProcess?
    private var admission: NativeOwnedReadProcess.Admission?
    private var locator: NativeGitToolLocator.Operation?
    private var scratch: Scratch?
    private var contentReservation: ProjectResourceBudget.Reservation?

    init(lease: any ProjectRepositoryReadLease, request: NativeGitReadRequest = .status, operationID: UUID = UUID(), generation: UUID = UUID(),
         deadline: ContinuousClock.Instant = .now.advanced(by: .seconds(15)), budget: ProjectResourceBudget,
         hooksForTesting: TestHooks = .init(), linkedPrimaryURL: URL? = nil) {
        self.lease = lease; self.request = request; self.operationID = operationID; self.generation = generation
        selection = lease.selection; self.deadline = deadline; self.budget = budget; hooks = hooksForTesting
        self.linkedPrimaryURL = linkedPrimaryURL
    }
    var isSettled: Bool { lock.withLock { settled } }
    var snapshot: Snapshot {
        lock.withLock { Snapshot(phase: phase, cancelled: cancelled, ownsLease: owned, isSettled: settled) }
    }
    private func sharedTask() -> Task<Outcome, Never> {
        lock.withLock {
            if let task { return task }
            // Unstructured task intentionally retains this owner through actual
            // filesystem/lease awaits, even if its caller disappears.
            let created = Task { [self] in await run() }
            task = created; return created
        }
    }
    func result() async -> Outcome {
        if Task.isCancelled { cancel() }
        let shared = sharedTask()
        return await withTaskCancellationHandler { await shared.value } onCancel: { self.cancel() }
    }
    func cancel() {
        let children = lock.withLock { () -> (NativeOwnedReadProcess?, NativeGitToolLocator.Operation?) in
            cancelled = true
            if cleanupDeadline == nil { cleanupDeadline = .now.advanced(by: .seconds(5)) }
            admission?.cancel()
            return (process, locator)
        }
        children.0?.cancel(); children.1?.cancel()
        // A fresh, allocated but unclaimed lease still needs claim/close. This
        // task never starts repository work once cancellation has been observed.
        _ = sharedTask()
    }
    /// One original cleanup attempt, not a new timeout on every retry. Later
    /// calls may finish physically settled owners without restarting generation.
    func drain() async -> Bool {
        cancel()
        while true {
            if isSettled { return true }
            _ = beginCleanupIfPossible()
            let end = lock.withLock { cleanupDeadline! }
            if ContinuousClock.now >= end { return isSettled }
            // Caller cancellation must not turn this bounded wait into a spin.
            await withCheckedContinuation { continuation in
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(20)) { continuation.resume() }
            }
        }
    }
    private func checkpoint(_ value: Phase) {
        lock.withLock { phase = value }
        hooks.checkpoint?(value)
    }
    private func check() throws {
        try lock.withLock {
            if cancelled { throw Failure.cancelled }
            if ContinuousClock.now >= deadline { throw Failure.timedOut }
        }
    }
    private func validate() async throws {
        try check()
        do { try await lease.validate() } catch { throw Failure.accessRevoked }
        try check()
    }
    private func run() async -> Outcome {
        var status: GitStatusSnapshot?
        var branchReceipt: BranchReceipt?
        var historyReceipt: HistoryReceipt?
        var commitFilesReceipt: CommitFilesReceipt?
        var commitDiffReceipt: CommitDiffReceipt?
        var worktreeReceipt: WorktreeReceipt?
        var recognizedRecoveryPaths = Set<Data>()
        var preview: PreviewReceipt?
        var indexSHA256: Data?
        var fileObservation: NativeGitSelectedFileObservation.Snapshot?
        var failure: Failure?
        do {
            checkpoint(.claiming)
            do { try await lease.claim() } catch { throw Failure.leaseNotOwned }
            lock.withLock { owned = true }
            try await validate()
            if case .selectedFile(let anchor) = request { try validatePreviewSelection(anchor) }
            let reservation = try budget.reserve([.init(.activeContentRead)], windowID: selection.windowID)
            lock.withLock { contentReservation = reservation }
            let repository = try repositoryPath()
            if let primaryURL = linkedPrimaryURL {
                let fixture = hooks.unscopedLinkedFixture
                layout = try NativeGitRepositoryLayout.open(repository: repository, checkout: lease.descriptor,
                    primaryURL: primaryURL, budget: budget,
                    startScope: { fixture || $0.startAccessingSecurityScopedResource() },
                    stopScope: { if !fixture { $0.stopAccessingSecurityScopedResource() } })
            }
            let created = try Scratch(budget: budget)
            lock.withLock { scratch = created }
            hooks.scratchCreated?(created.root)
            checkpoint(.locating)
            try check()
            let resolver = try NativeGitToolLocator.Operation(scratch: created.locator, cwdDescriptor: created.locatorFD,
                lifetime: self, deadline: deadline)
            lock.withLock { locator = resolver; if cancelled { resolver.cancel() } }
            let resolved = await resolver.result()
            let tool: NativeGitToolLocator.Tool
            switch resolved {
            case .ready(let value): tool = value
            case .cleanupIncomplete(let why):
                lock.withLock { if cleanupDeadline == nil { cleanupDeadline = .now } }
                switch why {
                case .cancelled: throw Failure.cancelled
                case .timedOut: throw Failure.timedOut
                default: throw Failure.unsupportedTool
                }
            case .failed(let why):
                switch why {
                case .cancelled: throw Failure.cancelled
                case .timedOut: throw Failure.timedOut
                default: throw Failure.unsupportedTool
                }
            }
            guard resolver.isSettled else { throw Failure.cleanupFailed }
            lock.withLock { locator = nil }
            try await validate()
            guard Data(try repositoryPath().path.utf8) == Data(repository.path.utf8) else { throw Failure.repositoryChanged }
            let sandbox = try NativeGitReadSandbox.prepare(tool: tool, repository: repository, scratch: created.home,
                layout: layout)
            checkpoint(.controls)
            let original = try controls(validatingIndex: true)
            indexSHA256 = original.indexSHA256
            try await validate()
            checkpoint(.configuration)
            let config = try await execute(.configuration, sandbox: sandbox, repository: repository, stdoutLimit: 1_048_576)
            do { _ = try GitRepositoryConfiguration.validate(config) } catch { throw Failure.unsupportedRepository }
            guard try controls() == original else { throw Failure.repositoryChanged }
            checkpoint(.status)
            let parsed = try await readStatus(sandbox: sandbox, repository: repository)
            switch request {
            case .status:
                status = parsed
                recognizedRecoveryPaths = try NativeGitRecoveryMetadata(budget: budget).classify(
                    root: lease.descriptor, expectedRoot: selection.rootIdentity, status: parsed, check: check)
            case .selectedFile(let anchor):
                try requireAnchor(anchor, in: parsed)
                let observed = try await readPreview(anchor, sandbox: sandbox, repository: repository)
                fileObservation = observed.file
                checkpoint(.revalidatingStatus)
                let finalStatus = try await readStatus(sandbox: sandbox, repository: repository)
                try requireAnchor(anchor, in: finalStatus)
                preview = PreviewReceipt(operationID: operationID, generation: generation,
                    selection: selection, anchor: anchor, payload: observed.payload,
                    mutationBinding: .init(file: observed.file, indexSHA256: original.indexSHA256))
            case .branches:
                let bytes = try await execute(.branches, sandbox: sandbox, repository: repository, stdoutLimit: 1_048_576)
                let branches = try NativeGitBranchHistory.parseBranches(bytes, current: parsed.branch)
                branchReceipt = BranchReceipt(operationID: operationID, generation: generation, selection: selection,
                                              status: parsed, branches: branches)
            case .history(let skip):
                guard case .commit(let head) = parsed.head else { throw Failure.unsupportedRepository }
                let bytes = try await execute(.history(oid: head, skip: skip), sandbox: sandbox,
                                              repository: repository, stdoutLimit: 4 * 1_048_576)
                let commits = try NativeGitBranchHistory.parseHistory(bytes)
                historyReceipt = HistoryReceipt(operationID: operationID, generation: generation, selection: selection,
                                                status: parsed, skip: skip, commits: commits)
            case .commitFiles(let oid):
                let bytes = try await execute(.commitFiles(oid: oid), sandbox: sandbox,
                                              repository: repository, stdoutLimit: 4 * 1_048_576)
                let files = try NativeGitBranchHistory.parseChangedFiles(bytes)
                commitFilesReceipt = CommitFilesReceipt(operationID: operationID, generation: generation,
                                                        selection: selection, status: parsed, oid: oid, files: files)
            case .commitDiff(let oid, let path):
                let bytes = try await execute(.commitDiff(oid: oid, path: path), sandbox: sandbox,
                                              repository: repository, stdoutLimit: GitSelectedDiff.maximumRawBytes)
                guard !bytes.isEmpty else { throw Failure.malformedResponse }
                commitDiffReceipt = CommitDiffReceipt(operationID: operationID, generation: generation,
                                                      selection: selection, status: parsed, oid: oid, path: path,
                                                      payload: classify(bytes, isPatch: true))
            case .worktrees:
                let bytes = try await execute(.worktrees, sandbox: sandbox, repository: repository, stdoutLimit: 1_048_576)
                worktreeReceipt = WorktreeReceipt(operationID: operationID, generation: generation,
                                                  selection: selection, status: parsed,
                                                  worktrees: try NativeGitWorktreeSnapshot.parse(bytes))
            }
            switch request {
            case .status, .selectedFile: break
            default:
                let finalStatus = try await readStatus(sandbox: sandbox, repository: repository)
                guard finalStatus.head == parsed.head, finalStatus.branch == parsed.branch else {
                    throw Failure.repositoryChanged
                }
            }
            checkpoint(.validating)
            guard try controls() == original, Data(try repositoryPath().path.utf8) == Data(repository.path.utf8) else { throw Failure.repositoryChanged }
            try await validate()
            if let fileObservation {
                try NativeGitSelectedFileObservation(budget: budget).revalidate(fileObservation,
                    root: lease.descriptor, check: check)
                try await validate()
            }
        } catch { failure = mapped(error) }
        lock.withLock {
            workFinished = true
            if failure != nil && cleanupDeadline == nil { cleanupDeadline = .now.advanced(by: .seconds(5)) }
        }
        // Failed transports may have closed both readers without EOF. They can
        // release physical ownership, but can never turn into a valid capture.
        if let cleanup = beginCleanupIfPossible(), await cleanup.value {
            if let failure { return .failed(failure) }
            do { try check() } catch { return .failed(mapped(error)) }
            if let preview { return .previewReady(preview) }
            if let branchReceipt { return .branchesReady(branchReceipt) }
            if let historyReceipt { return .historyReady(historyReceipt) }
            if let commitFilesReceipt { return .commitFilesReady(commitFilesReceipt) }
            if let commitDiffReceipt { return .commitDiffReady(commitDiffReceipt) }
            if let worktreeReceipt { return .worktreesReady(worktreeReceipt) }
            if let status {
                return .ready(Receipt(operationID: operationID, generation: generation, selection: selection, status: status, indexSHA256: indexSHA256,
                                      recognizedRecoveryPaths: recognizedRecoveryPaths))
            }
            return .failed(.unavailable)
        }
        return .cleanupIncomplete(failure ?? .cleanupFailed)
    }
    private func validatePreviewSelection(_ anchor: NativeGitPreviewSelection) throws {
        guard anchor.project == selection else { throw Failure.accessRevoked }
        do { _ = try NativeGitReadSandbox.argumentPath(anchor.entry.path.bytes) }
        catch { throw Failure.unsupportedRepository }
        let components = anchor.entry.path.bytes.split(separator: 47)
        guard !components.contains(where: { name in
            name.map { (65...90).contains($0) ? $0 + 32 : $0 }.elementsEqual(".git".utf8)
        }), !anchor.entry.modes.contains(where: { !["000000", "100644", "100755"].contains($0) }) else {
            throw Failure.unsupportedRepository
        }
        switch anchor.scope {
        case .untracked:
            guard anchor.entry.kind == .untracked else { throw Failure.unsupportedRepository }
        case .staged:
            guard anchor.entry.kind == .ordinary, let code = anchor.entry.indexStatus, code != 46 else {
                throw Failure.unsupportedRepository
            }
        case .workingTree:
            guard anchor.entry.kind == .unmerged ||
                    (anchor.entry.kind == .ordinary && anchor.entry.worktreeStatus != nil && anchor.entry.worktreeStatus != 46) else {
                throw Failure.unsupportedRepository
            }
        }
    }
    private func requireAnchor(_ anchor: NativeGitPreviewSelection, in status: GitStatusSnapshot) throws {
        let matches = status.entries.filter { $0.path.bytes == anchor.entry.path.bytes }
        guard status.head == anchor.head, status.branch == anchor.branch,
              matches.count == 1, matches[0] == anchor.entry else { throw Failure.repositoryChanged }
    }
    private func readStatus(sandbox: NativeGitReadSandbox.Description, repository: URL) async throws -> GitStatusSnapshot {
        let bytes = try await execute(.status, sandbox: sandbox, repository: repository, stdoutLimit: 4 * 1_048_576)
        let parsed: GitStatusSnapshot
        do { parsed = try GitStatusParser.parse(bytes) } catch { throw Failure.malformedResponse }
        guard parsed.entries.allSatisfy({ entry in
            entry.submodule == nil || entry.submodule == "N..."
        }), !parsed.entries.contains(where: { entry in
            entry.kind == .ignored || entry.modes.contains("160000") || entry.modes.contains("040000")
        }) else { throw Failure.unsupportedRepository }
        return parsed
    }
    private func readPreview(_ anchor: NativeGitPreviewSelection, sandbox: NativeGitReadSandbox.Description,
                             repository: URL) async throws -> (payload: PreviewPayload, file: NativeGitSelectedFileObservation.Snapshot?) {
        let observer = NativeGitSelectedFileObservation(budget: budget)
        var file: NativeGitSelectedFileObservation.Snapshot?
        if anchor.scope != .staged {
            checkpoint(.observingFile)
            try await validate()
            file = try observer.capture(root: lease.descriptor, expectedRoot: selection.rootIdentity,
                path: anchor.entry.path.bytes,
                allowAbsent: anchor.scope == .staged || anchor.entry.worktreeStatus == 68, check: check)
            try await validate()
        }
        let payload: PreviewPayload
        if anchor.scope == .untracked || anchor.entry.kind == .unmerged {
            guard let bytes = file?.bytes else { throw Failure.repositoryChanged }
            payload = classify(bytes, isPatch: false)
        } else {
            checkpoint(.summary)
            let bytes = try await execute(.diffSummary(path: anchor.entry.path.bytes, staged: anchor.scope == .staged),
                sandbox: sandbox, repository: repository, stdoutLimit: GitSelectedDiff.maximumSummaryBytes)
            let summary: GitSelectedDiffSummary
            do { summary = try GitSelectedDiff.parseNumstat(bytes, expectedPath: anchor.entry.path.bytes) }
            catch { throw Failure.malformedResponse }
            if summary == .binary {
                payload = .binary
            } else {
                checkpoint(.patch)
                do {
                    let patch = try await execute(.diff(path: anchor.entry.path.bytes, staged: anchor.scope == .staged),
                        sandbox: sandbox, repository: repository, stdoutLimit: GitSelectedDiff.maximumRawBytes)
                    // A changed row plus no patch is an inconsistent observation,
                    // not a clean result. Empty untracked files take the path above.
                    guard !patch.isEmpty else { throw Failure.repositoryChanged }
                    let classified = classify(patch, isPatch: true)
                    if case .text(let text) = classified {
                        switch summary {
                        case .none, .text(added: 0, deleted: 0):
                            guard text.hunkLineIndices.isEmpty else { throw Failure.malformedResponse }
                            payload = .metadataOnly
                        case .text:
                            guard !text.hunkLineIndices.isEmpty else { throw Failure.malformedResponse }
                            payload = classified
                        case .binary: throw Failure.malformedResponse
                        }
                    } else { payload = classified }
                } catch Failure.tooLarge {
                    // execute only reports outputLimit after physical settlement.
                    // The remaining content/status/control checks still run.
                    payload = .tooLarge
                }
            }
        }
        if anchor.scope == .staged, NativeGitHunkSelection.supports(anchor), case .text(let text) = payload,
           (try? GitSelectedPatch.parse(text.rawBytes, expectedPath: anchor.entry.path.bytes)) != nil {
            // Working-file binding is optional for staged previews: special or
            // oversized work files remain viewable, but cannot authorize hunks.
            do {
                file = try observer.capture(root: lease.descriptor, expectedRoot: selection.rootIdentity,
                    path: anchor.entry.path.bytes, allowAbsent: true, check: check)
            } catch NativeGitSelectedFileObservation.Failure.unsupportedFile { }
              catch NativeGitSelectedFileObservation.Failure.tooLarge { }
        }
        // Caller revalidates this after the final status/control observations,
        // so a same-XY content change during that last child cannot publish.
        return (payload, file)
    }
    private func classify(_ data: Data, isPatch: Bool) -> PreviewPayload {
        switch GitSelectedDiff.classifyText(data, isPatch: isPatch) {
        case .text(let value): return .text(value)
        case .nonText: return .nonText
        case .tooLarge: return .tooLarge
        }
    }
    private func beginCleanupIfPossible() -> Task<Bool, Never>? {
        lock.withLock {
            if let cleanupTask { return cleanupTask }
            guard workFinished, locator == nil || locator!.isSettled,
                  process == nil || process!.snapshot.cleanup == .settled else { return nil }
            // Breaking child->lifetime->operation cycles is permitted only after
            // their physical settlement and the last syscall worker has returned.
            process = nil; admission = nil; locator = nil
            let closeLease = owned
            let created = Task { [self] in
                checkpoint(.cleaning)
                layout?.closeAfterDrain()
                layout = nil
                if closeLease { await lease.closeAfterDrain() }
                let disposable = lock.withLock { scratch }
                do { try disposable?.remove() } catch {
                    lock.withLock {
                        cleanupTask = nil // Retry physical cleanup only, never status.
                        if cleanupDeadline == nil { cleanupDeadline = .now.advanced(by: .seconds(5)) }
                    }
                    return false
                }
                lock.withLock {
                    scratch = nil; contentReservation?.release(); contentReservation = nil
                    owned = false; settled = true; phase = .settled
                }
                return true
            }
            cleanupTask = created
            return created
        }
    }
    private func controls(validatingIndex: Bool = false) throws -> NativeGitRepositoryControls {
        try check()
        if validatingIndex {
            let captured = try NativeGitRepositoryControls.captureIncludingIndex(root: lease.descriptor,
                expectedRoot: selection.rootIdentity, budget: budget, layout: layout, check: check)
            if let bytes = captured.indexBytes {
                do { _ = try GitIndexValidation.validate(bytes, check: check) }
                catch let value as Failure { throw value }
                catch { throw Failure.unsupportedRepository }
            }
            return captured.controls
        }
        return try NativeGitRepositoryControls.capture(root: lease.descriptor,
            expectedRoot: selection.rootIdentity, budget: budget, layout: layout, check: check)
    }
    private func execute(_ command: NativeGitReadSandbox.Command, sandbox: NativeGitReadSandbox.Description,
                         repository: URL, stdoutLimit: Int) async throws -> Data {
        try await validate()
        guard Data(try repositoryPath().path.utf8) == Data(repository.path.utf8) else { throw Failure.repositoryChanged }
        let arguments = try sandbox.arguments(for: command)
        try check()
        let child = try lock.withLock { () throws -> NativeOwnedReadProcess in
            guard !cancelled else { throw Failure.cancelled }
            guard ContinuousClock.now < deadline else { throw Failure.timedOut }
            let request = NativeOwnedReadProcess.Admission(deadline: deadline)
            admission = request
            let child: NativeOwnedReadProcess
            let limits = NativeOwnedReadProcess.Limits(stdoutBytes: stdoutLimit, stderrBytes: 32 * 1024)
            if let hook = hooks.process {
                child = try NativeOwnedReadProcess.launchForTesting(executable: sandbox.executable, arguments: arguments,
                    cwdDescriptor: lease.descriptor, environment: sandbox.environment, lifetime: self,
                    admission: request, limits: limits, hooks: hook)
            } else {
                child = try NativeOwnedReadProcess.launch(executable: sandbox.executable, arguments: arguments,
                    cwdDescriptor: lease.descriptor, environment: sandbox.environment, lifetime: self,
                    admission: request, limits: limits)
            }
            process = child
            return child
        }
        let outcome = await child.result()
        let capture: NativeOwnedReadProcess.Capture
        switch outcome { case .settled(let value), .incomplete(let value): capture = value }
        guard capture.snapshot.cleanup == .settled else {
            // The transport has already spent its original cleanup attempt.
            // Retrying drain must not grant another five seconds of waiting.
            lock.withLock { if cleanupDeadline == nil { cleanupDeadline = .now } }
            if capture.snapshot.process == .ownershipUnknown { throw Failure.ownershipUnknown }
            throw Failure.cleanupFailed
        }
        lock.withLock { process = nil; admission = nil }
        try await validate()
        switch capture.snapshot.termination {
        case .outputLimit: throw Failure.tooLarge
        case .timedOut: throw Failure.timedOut
        case .cancelled: throw Failure.cancelled
        default: break
        }
        guard capture.snapshot.termination == .exited, capture.exitCode == 0,
              capture.snapshot.stdoutEOF, capture.snapshot.stderrEOF, capture.snapshot.readersClosed,
              capture.snapshot.process == .confirmed, capture.stderr.isEmpty else { throw Failure.commandFailed }
        return capture.stdout
    }
    private func repositoryPath() throws -> URL {
        try check()
        guard try ProjectDescriptorIdentity.read(lease.descriptor).fileIdentity == selection.rootIdentity else {
            throw Failure.repositoryChanged
        }
        // Public Darwin fcntl.h: F_GETPATH returns the full path of this FD.
        var storage = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(lease.descriptor, F_GETPATH, &storage) == 0,
              let end = storage.firstIndex(of: 0) else { throw Failure.unavailable }
        let bytes = Data(storage.prefix(end).map { UInt8(bitPattern: $0) })
        guard let path = String(data: bytes, encoding: .utf8), Data(path.utf8) == bytes else { throw Failure.unsupportedRepository }
        let url = URL(fileURLWithPath: path, isDirectory: true)
        try NativeGitReadSandbox.validateDirectory(url)
        var named = stat()
        guard lstat(path, &named) == 0,
              try ProjectContentMetadata(named).identity.fileIdentity == selection.rootIdentity else { throw Failure.repositoryChanged }
        return url
    }
    private func mapped(_ error: Error) -> Failure {
        if let value = error as? Failure { return value }
        if let value = error as? ProjectFileContentError {
            switch value {
            case .changed: return .repositoryChanged
            case .notRegularFile, .hardLink, .unsupportedVolume, .unavailableContent: return .unsupportedRepository
            case .cancelled: return .cancelled
            case .readFailed, .fileDescriptorLimit, .busy: return .unavailable
            }
        }
        if let value = error as? NativeGitSelectedFileObservation.Failure {
            switch value {
            case .unsupportedPath, .unsupportedFile: return .unsupportedRepository
            case .changed: return .repositoryChanged
            case .tooLarge: return .tooLarge
            case .readFailed: return .unavailable
            }
        }
        if let value = error as? NativeGitRepositoryControls.Failure {
            switch value {
            case .notRepository: return .notRepository
            case .linkedWorktreeGitfile: return .linkedWorktreeGitfile
            case .unsupportedLayout: return .unsupportedRepository
            case .changed: return .repositoryChanged
            case .tooLarge: return .tooLarge
            case .unavailable: return .unavailable
            }
        }
        if let value = error as? NativeGitBranchHistory.Failure {
            switch value { case .malformed: return .malformedResponse; case .tooLarge: return .tooLarge }
        }
        if let value = error as? NativeGitWorktreeSnapshot.Failure {
            switch value { case .malformed: return .malformedResponse; case .tooLarge: return .tooLarge }
        }
        return .unavailable
    }

    /// Only this operation's fixed scratch names are removed. Unknown files are
    /// retained and make cleanup fail; no recursive deletion or repo path input.
    private final class Scratch: @unchecked Sendable {
        let root: URL, locator: URL, home: URL
        let rootFD: Int32, locatorFD: Int32
        private let identity: ProjectFileIdentity
        private let reservation: ProjectResourceBudget.Reservation
        init(budget: ProjectResourceBudget) throws {
            // Root, locator and at most two traversal/locator duplicate FDs.
            reservation = try budget.reserve([.init(.fileDescriptor, 4)])
            var template = Array("/private/tmp/FusionGitRead-XXXXXXXX".utf8CString)
            guard mkdtemp(&template) != nil else { throw Failure.unavailable }
            root = URL(fileURLWithPath: String(cString: template), isDirectory: true)
            locator = root.appendingPathComponent("locator", isDirectory: true)
            home = root.appendingPathComponent("home", isDirectory: true)
            let fd = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { _ = rmdir(root.path); throw Failure.unavailable }
            rootFD = fd
            do {
                identity = try ProjectDescriptorIdentity.read(fd).fileIdentity
                guard mkdirat(fd, "locator", 0o700) == 0, mkdirat(fd, "home", 0o700) == 0 else { throw Failure.unavailable }
                let child = openat(fd, "locator", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard child >= 0 else { throw Failure.unavailable }
                locatorFD = child
            } catch {
                // Empty-only rollback; never remove an unexpected populated tree.
                _ = unlinkat(fd, "home", AT_REMOVEDIR); _ = unlinkat(fd, "locator", AT_REMOVEDIR)
                Darwin.close(fd); _ = rmdir(root.path)
                throw error
            }
        }
        func remove() throws {
            for file in ["capability-repository/.git/config", "capability-repository/.git/HEAD", "capability-repository/probe.txt"] {
                try removeFixed(file, directory: false)
            }
            for directory in ["capability-repository/.git/objects", "capability-repository/.git/refs",
                              "capability-repository/.git", "capability-repository", "capability-home"] {
                try removeFixed(directory, directory: true)
            }
            guard unlinkat(rootFD, "home", AT_REMOVEDIR) == 0 || errno == ENOENT,
                  unlinkat(rootFD, "locator", AT_REMOVEDIR) == 0 || errno == ENOENT else { throw Failure.cleanupFailed }
            var named = stat()
            guard lstat(root.path, &named) == 0,
                  try ProjectContentMetadata(named).identity.fileIdentity == identity,
                  rmdir(root.path) == 0 else { throw Failure.cleanupFailed }
        }
        private func removeFixed(_ path: String, directory: Bool) throws {
            let components = path.split(separator: "/").map(String.init)
            var parent = fcntl(locatorFD, F_DUPFD_CLOEXEC, 3)
            guard parent >= 3 else { throw Failure.cleanupFailed }
            defer { Darwin.close(parent) }
            for component in components.dropLast() {
                let next = openat(parent, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                if next < 0 { if errno == ENOENT { return }; throw Failure.cleanupFailed }
                Darwin.close(parent); parent = next
            }
            var value = stat()
            if fstatat(parent, components.last!, &value, AT_SYMLINK_NOFOLLOW) != 0 {
                if errno == ENOENT { return }; throw Failure.cleanupFailed
            }
            guard value.st_uid == getuid(), value.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG),
                  directory || value.st_nlink == 1,
                  unlinkat(parent, components.last!, directory ? AT_REMOVEDIR : 0) == 0 else { throw Failure.cleanupFailed }
        }
        deinit { Darwin.close(locatorFD); Darwin.close(rootFD); reservation.release() }
    }
}
