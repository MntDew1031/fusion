import CryptoKit
import Darwin
import FusionCore
import Foundation

/// Creates one reviewable Local Worker task without ever making the selected
/// project writable. The task has no model process or workspace binding yet:
/// it first receives an independently copied checkout, a fixed local branch,
/// and receipt-grade baseline Git evidence.
///
/// The caller must mint the `ProjectRepositoryReadLease` from a live native
/// action. Decoded task data, a remembered project, or a durable task record
/// cannot construct this operation or reopen the source checkout.
actor NativeLocalWorkerProvisioningOperation {
    enum Failure: Error, Equatable, Sendable {
        case cancelled
        case timedOut
        case sourceUnavailable
        case privateCheckoutUnavailable
        case unsupportedGit
        case gitExecutionFailed
        case malformedGitEvidence
        /// `NativeLocalWorkerTaskStore.create` is the only durable commit. Its
        /// implementation does not expose a pre-write result, so an error is
        /// never retried or adopted by this operation.
        case commitUncertain
        case cleanupIncomplete
        case invalidRequest
    }

    enum Outcome: Sendable {
        case provisioned(NativeLocalWorkerTaskStore.Task)
        case failed(Failure)
        /// An original child cleanup or scratch cleanup is still retained by
        /// this operation. The private checkout is intentionally preserved.
        case cleanupIncomplete(Failure)
    }

    struct Request: Sendable {
        let modelID: String
        let modelRoute: NativeLocalWorkerModelRoute?
        let brief: String
        let compactPlan: String
        let allowedPaths: [String]
        let validationCommands: [String]
        let scope: NativeLocalWorkerTaskStore.ScopeSnapshot

        init(modelID: String, brief: String, compactPlan: String, allowedPaths: [String],
             validationCommands: [String], scope: NativeLocalWorkerTaskStore.ScopeSnapshot,
             modelRoute: NativeLocalWorkerModelRoute? = nil) {
            self.modelID = modelID
            self.modelRoute = modelRoute
            self.brief = brief
            self.compactPlan = compactPlan
            self.allowedPaths = allowedPaths
            self.validationCommands = validationCommands
            self.scope = scope
        }
    }

    private let store: NativeLocalWorkerTaskStore
    private let sourceLease: any ProjectRepositoryReadLease
    private let privateParent: NativeLocalWorkerPrivateCheckoutParent
    private let request: Request
    private let taskID: UUID
    private let deadline: ContinuousClock.Instant

    private var cancelled = false
    private var claimedSourceLease = false
    private var process: NativeOwnedReadProcess?
    private var locator: NativeGitToolLocator.Operation?
    private var scratch: Scratch?
    /// Retain both the checkout descriptor and its exact parent mapping until
    /// the last fixed Git child has physically settled.
    private var retainedCheckout: NativeLocalWorkerPrivateCheckout?
    private var sharedResult: Task<Outcome, Never>?
    /// Fixed phase labels are safe to surface in a future task row. They never
    /// include a path, tool output, project bytes, or provider request.
    private var stage = "not-started"

    var diagnosticStage: String { stage }

    init(store: NativeLocalWorkerTaskStore,
         sourceLease: any ProjectRepositoryReadLease,
         privateParent: NativeLocalWorkerPrivateCheckoutParent,
         request: Request,
         taskID: UUID = UUID(),
         deadline: ContinuousClock.Instant = .now.advanced(by: .seconds(45))) {
        self.store = store
        self.sourceLease = sourceLease
        self.privateParent = privateParent
        self.request = request
        self.taskID = taskID
        self.deadline = deadline
    }

    /// The returned task is ready for a later explicit Start/Resume action. A
    /// provisioned task does not carry a source descriptor, project bookmark,
    /// browser grant, workspace binding, or model continuation.
    func result() async -> Outcome {
        if Task.isCancelled { cancel() }
        let shared: Task<Outcome, Never>
        if let sharedResult {
            shared = sharedResult
        } else {
            let created = Task { [self] in await run() }
            sharedResult = created
            shared = created
        }
        return await withTaskCancellationHandler(operation: {
            await shared.value
        }, onCancel: {
            Task { await self.cancel() }
        })
    }

    /// Stops only this original provisioning attempt. It does not delete a
    /// named checkout: an interrupted or uncertain private artifact is kept
    /// inert for later investigation rather than reused as task authority.
    func cancel() {
        cancelled = true
        process?.cancel()
        locator?.cancel()
    }

    /// Callers that need to close a presentation owner can wait for the one
    /// original child attempt. A false result leaves the operation retained by
    /// the incomplete process and avoids a second generation.
    func drain() async -> Bool {
        cancel()
        _ = await result()
        guard let process else { return scratch == nil }
        return process.snapshot.cleanup == .settled && scratch == nil
    }

    private func run() async -> Outcome {
        var outcome: Outcome
        do {
            advance("validate-request")
            try check()
            try request.scope.validate()
            // A declared verification command is admitted only under the
            // explicit Full Access Start/Resume path that owns its private
            // checkout and process cleanup. A reviewed label cannot later be
            // upgraded into that owner.
            guard NativeLiteLLMQwenFamily.matching(request.modelID) == .qwen38,
                  !request.scope.toolNames.contains("runCommand") ||
                    request.scope.approvalMode == "fullAccess" else {
                throw Failure.invalidRequest
            }
            advance("claim-source")
            try await sourceLease.claim()
            claimedSourceLease = true
            try await validateSource()
            try privateParent.validate()

            advance("snapshot-source")
            let created = try NativeLocalWorkerTaskSnapshot.create(
                taskID: taskID,
                sourceDescriptor: sourceLease.descriptor,
                privateParentDescriptor: privateParent.descriptor
            )
            advance("retain-checkout")
            let checkout = try NativeLocalWorkerPrivateCheckout.open(parent: privateParent, snapshot: created)
            retainedCheckout = checkout
            try checkout.validate(initialHead: true)
            try await validateSource()

            advance("prepare-scratch")
            let createdScratch = try Scratch()
            scratch = createdScratch
            advance("discover-git")
            let tool = try await locateTool(using: createdScratch)
            try check()
            try checkout.validate(initialHead: true)
            advance("prepare-git")
            let sandbox = try NativeLocalWorkerGitSandbox.prepare(tool: tool, checkout: checkout, scratch: createdScratch.home)

            advance("create-branch")
            let branchOutput = try await execute(.createTaskBranch, sandbox: sandbox, checkout: checkout)
            guard branchOutput.isEmpty else { throw Failure.malformedGitEvidence }
            try check()
            try checkout.validate()
            advance("capture-head")
            let head = try Self.parseGitOID(try await execute(.head, sandbox: sandbox, checkout: checkout))
            advance("capture-status")
            let status = try await execute(.status, sandbox: sandbox, checkout: checkout)
            let parsedStatus: GitStatusSnapshot
            do {
                parsedStatus = try GitStatusParser.parse(status)
            } catch {
                throw Failure.malformedGitEvidence
            }
            guard case .commit(let statusHead) = parsedStatus.head,
                  statusHead == head,
                  parsedStatus.branch == Data(NativeLocalWorkerTaskSnapshot.branchName(for: taskID).utf8) else {
                throw Failure.malformedGitEvidence
            }
            advance("capture-diff")
            let diff = try await execute(.diff, sandbox: sandbox, checkout: checkout)
            try check()
            try checkout.validate()
            try await validateSource()

            advance("prepare-durable-task")
            let project = try store.projectSnapshotForPersistence(
                selection: sourceLease.selection,
                sourceDescriptor: sourceLease.descriptor
            )
            let worktree = NativeLocalWorkerTaskStore.WorktreeSnapshot(
                relativePath: ".",
                repositoryIdentity: Self.digest(sourceLease.selection.rootIdentity.bytes),
                rootIdentity: try Self.checkoutIdentity(checkout.snapshot),
                baseHEAD: head,
                branch: NativeLocalWorkerTaskSnapshot.branchName(for: taskID),
                statusDigest: Self.baselineDigest(status: status, diff: diff),
                checkoutWitness: .init(snapshot: checkout.snapshot)
            )
            let draft = try NativeLocalWorkerTaskStore.Draft(
                taskID: taskID,
                brief: request.brief,
                compactPlan: request.compactPlan,
                allowedPaths: request.allowedPaths,
                validationCommands: request.validationCommands,
                project: project,
                worktree: worktree,
                scope: request.scope
            )

            // Scratch is not part of the durable task. Remove its fixed names
            // while the checkout and source lease are still retained, before
            // publication. A cleanup failure therefore cannot leave a ready
            // task that merely appears provisioned.
            advance("clean-scratch")
            try createdScratch.remove()
            self.scratch = nil
            try check()

            // Never call `tasks()`, retry `create`, or delete the private root
            // after this statement throws. The store controls its own durable
            // reservation protocol, and an error is therefore commit-uncertain.
            advance("persist-task")
            let task: NativeLocalWorkerTaskStore.Task
            do {
                task = try await store.create(draft, modelID: request.modelID, modelRoute: request.modelRoute)
            } catch {
                throw Failure.commitUncertain
            }
            // Do not observe cancellation after publication: the durable task
            // is the only truthful result once this statement has returned.
            retainedCheckout = nil
            advance("provisioned")
            outcome = .provisioned(task)
        } catch {
            outcome = classify(error)
        }

        if claimedSourceLease {
            await sourceLease.closeAfterDrain()
        }

        // A still-owned child uses the retained checkout/scratch. Do not clean
        // a pathname while it remains alive, and do not report a failed task as
        // a cleanly settled provisioning attempt.
        if let process, process.snapshot.cleanup != .settled {
            return .cleanupIncomplete(.cleanupIncomplete)
        }
        process = nil
        retainedCheckout = nil

        guard let scratch else { return outcome }
        do {
            try scratch.remove()
            self.scratch = nil
            return outcome
        } catch {
            return .cleanupIncomplete(.cleanupIncomplete)
        }
    }

    private func locateTool(using scratch: Scratch) async throws -> NativeGitToolLocator.Tool {
        try check()
        let operation = try NativeGitToolLocator.Operation(
            scratch: scratch.locator,
            cwdDescriptor: scratch.locatorDescriptor,
            lifetime: self,
            deadline: deadline
        )
        locator = operation
        let outcome = await operation.result()
        locator = nil
        try check()
        switch outcome {
        case .ready(let tool):
            guard operation.isSettled else { throw Failure.cleanupIncomplete }
            return tool
        case .failed(let failure):
            switch failure {
            case .cancelled: throw Failure.cancelled
            case .timedOut: throw Failure.timedOut
            default: throw Failure.unsupportedGit
            }
        case .cleanupIncomplete:
            throw Failure.cleanupIncomplete
        }
    }

    private func execute(
        _ command: NativeLocalWorkerGitSandbox.Command,
        sandbox: NativeLocalWorkerGitSandbox.Description,
        checkout: NativeLocalWorkerPrivateCheckout
    ) async throws -> Data {
        try check()
        try checkout.validate(initialHead: command == .createTaskBranch)
        let invocation = try sandbox.invocation(for: command)
        let admission = NativeOwnedReadProcess.Admission(deadline: deadline)
        let child = try NativeOwnedReadProcess.launch(
            executable: invocation.executable,
            arguments: invocation.arguments,
            cwdDescriptor: checkout.descriptor,
            environment: invocation.environment,
            lifetime: self,
            admission: admission,
            limits: .init(stdoutBytes: 1_048_576, stderrBytes: 32_768, cleanupTimeout: .seconds(5))
        )
        process = child
        let outcome = await child.result()
        guard case .settled(let capture) = outcome else {
            throw Failure.cleanupIncomplete
        }
        process = nil
        try check()
        try invocation.revalidateAfterExecution()
        guard capture.snapshot.termination == .exited,
              capture.exitCode == 0,
              capture.stderr.isEmpty,
              capture.snapshot.stdoutEOF,
              capture.snapshot.stderrEOF,
              capture.snapshot.readersClosed,
              capture.snapshot.process == .confirmed else {
            throw Failure.gitExecutionFailed
        }
        return capture.stdout
    }

    private func validateSource() async throws {
        try check()
        do {
            try await sourceLease.validate()
        } catch {
            throw Failure.sourceUnavailable
        }
        try check()
    }

    private func check() throws {
        if cancelled || Task.isCancelled { throw Failure.cancelled }
        if ContinuousClock.now >= deadline { throw Failure.timedOut }
    }

    private func advance(_ value: String) {
        stage = value
    }

    private func classify(_ error: Error) -> Outcome {
        if let failure = error as? Failure { return .failed(failure) }
        // Input validation has not published anything at this point. Keep it
        // distinct from a private-checkout fault so the queue can let the user
        // correct its brief, scope, or plan without implying artifact damage.
        if error is NativeLocalWorkerTaskStore.StoreError {
            return .failed(.invalidRequest)
        }
        if error is NativeLocalWorkerTaskSnapshot.Failure ||
            error is NativeLocalWorkerPrivateCheckout.Failure ||
            error is NativeLocalWorkerPrivateCheckoutParent.Failure {
            return .failed(.privateCheckoutUnavailable)
        }
        if error is NativeGitToolLocator.Failure || error is NativeLocalWorkerGitSandbox.Failure {
            return .failed(.unsupportedGit)
        }
        return .failed(.privateCheckoutUnavailable)
    }

    private static func parseGitOID(_ bytes: Data) throws -> String {
        guard let value = String(data: bytes, encoding: .utf8), value.last == "\n",
              !value.contains("\r"), !value.dropLast().contains("\n") else {
            throw Failure.malformedGitEvidence
        }
        let oid = String(value.dropLast())
        guard (oid.utf8.count == 40 || oid.utf8.count == 64), oid.utf8.allSatisfy({ byte in
            (48...57).contains(byte) || (97...102).contains(byte)
        }) else {
            throw Failure.malformedGitEvidence
        }
        return oid
    }

    private static func checkoutIdentity(_ snapshot: NativeLocalWorkerTaskSnapshot.Snapshot) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return digest(try encoder.encode(snapshot.rootIdentity))
    }

    private static func baselineDigest(status: Data, diff: Data) -> String {
        var bytes = Data("fusion.local-worker.baseline-v1\0".utf8)
        bytes.append(status)
        bytes.append(0)
        bytes.append(diff)
        return digest(bytes)
    }

    private static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    /// A private, fixed-name scratch tree under `/private/tmp`. Deletion is
    /// descriptor-relative and only removes the exact files Git discovery is
    /// documented to create; unknown contents fail cleanup and remain intact.
    private typealias Scratch = NativeLocalWorkerGitScratch

}
