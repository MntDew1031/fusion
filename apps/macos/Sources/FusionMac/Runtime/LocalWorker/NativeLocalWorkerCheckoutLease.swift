import Darwin
import Foundation
import FusionCore

struct NativeLocalWorkerAuthorizedWorkspaceHandler: Sendable {
    let orderedToolNames: [String]
    let handler: NativeWorkspaceToolHandler
}

/// Live, non-persisted authority for creating one workspace binding rooted at an
/// already retained private checkout. Production implementations are minted by
/// an explicit Local Worker Start/Resume action. The lease deliberately does not
/// pass the durable approval-mode label to this owner: decoded task data can
/// constrain a fresh grant, but can never recreate Review or Full Access.
protocol NativeLocalWorkerAuthorizedWorkspaceBindingOwner: Sendable {
    func validate(
        checkout: NativeLocalWorkerPrivateCheckout,
        taskID: UUID,
        selection: ProjectSelectionContext,
        orderedToolNames: [String],
        validationCommands: [NativeLocalWorkerTaskStore.ValidationCommand]
    ) async throws

    /// Builds only the handler/approval flow around the exact host opened by the
    /// lease. It cannot substitute a source-rooted `NativeWorkspaceRunBinding`.
    func makeHandler(
        checkout: NativeLocalWorkerPrivateCheckout,
        workspaceHost: NativeAgentWorkspaceHost,
        taskID: UUID,
        selection: ProjectSelectionContext,
        orderedToolNames: [String],
        validationCommands: [NativeLocalWorkerTaskStore.ValidationCommand]
    ) async throws -> NativeLocalWorkerAuthorizedWorkspaceHandler

    /// Revokes the fresh run authority and any binding it created.
    func cancel() async
    /// Joins native work retained by this exact authorization owner.
    func drain() async -> Bool
}

/// Fresh, run-local Full Access for a Local Worker. It is constructed only by
/// the visible Start/Resume action after the user has selected Full Access for
/// that action; the inert `approvalMode` stored on a task can restrict that
/// action but cannot construct this owner. Its optional command path resolves
/// task-owned immutable declarations into the same one-shot native command
/// host used by reviewed project access. It never exposes raw shell text, a
/// terminal session, or browser authority.
actor NativeLocalWorkerFullAccessBindingOwner: NativeLocalWorkerAuthorizedWorkspaceBindingOwner {
    enum Failure: Error, Equatable, Sendable {
        case cancelled
        case invalidCheckout
    }

    private var cancelled = false
    private var host: NativeAgentWorkspaceHost?
    private var commandHost: NativeAgentCommandHost?
    /// This owner is single-run authority. The surrounding lease already
    /// validates every argument, but retain its exact identity here as well so
    /// this reusable seam cannot silently accept a later task, source
    /// selection, or replacement private checkout.
    private struct RunIdentity: Equatable, Sendable {
        let taskID: UUID
        let selection: ProjectSelectionContext
        let checkout: NativeLocalWorkerTaskSnapshot.Snapshot
    }
    private var runIdentity: RunIdentity?
    /// Retains a revoked command host until its exact process settlement is
    /// observed. Clearing the active field during cancellation must not turn an
    /// in-flight command into a false successful drain.
    private var drainingCommandHost: NativeAgentCommandHost?

    func validate(
        checkout: NativeLocalWorkerPrivateCheckout,
        taskID: UUID,
        selection: ProjectSelectionContext,
        orderedToolNames: [String],
        validationCommands: [NativeLocalWorkerTaskStore.ValidationCommand]
    ) async throws {
        guard !cancelled else { throw Failure.cancelled }
        try validateRunIdentity(checkout: checkout, taskID: taskID, selection: selection)
        try checkout.validate()
        guard orderedToolNames.allSatisfy(NativeLocalWorkerTaskStore.supportedToolNames.contains),
              (!orderedToolNames.contains("runCommand") || !validationCommands.isEmpty),
              Set(validationCommands.map(\.id)).count == validationCommands.count else {
            throw Failure.invalidCheckout
        }
        try validationCommands.forEach { try $0.validate() }
    }

    func makeHandler(
        checkout: NativeLocalWorkerPrivateCheckout,
        workspaceHost: NativeAgentWorkspaceHost,
        taskID: UUID,
        selection: ProjectSelectionContext,
        orderedToolNames: [String],
        validationCommands: [NativeLocalWorkerTaskStore.ValidationCommand]
    ) async throws -> NativeLocalWorkerAuthorizedWorkspaceHandler {
        try await validate(checkout: checkout, taskID: taskID, selection: selection,
                           orderedToolNames: orderedToolNames,
                           validationCommands: validationCommands)
        guard host == nil else { throw Failure.invalidCheckout }
        let commands: NativeAgentCommandHost?
        if orderedToolNames.contains("runCommand") {
            let candidate = try NativeAgentCommandHost(
                rootURL: checkout.root,
                grantID: workspaceHost.grantID,
                timeoutPolicy: .declaredLocalWorkerCommand
            )
            guard candidate.rootIdentity == workspaceHost.rootIdentity else {
                await candidate.revoke()
                throw Failure.invalidCheckout
            }
            commands = candidate
        } else {
            commands = nil
        }
        host = workspaceHost
        commandHost = commands
        let declarations = Dictionary(uniqueKeysWithValues: validationCommands.map { ($0.id, $0) })
        return .init(orderedToolNames: orderedToolNames, handler: { [weak self] call, context in
            guard let self, await self.isActive(host: workspaceHost) else {
                return .init(success: false, output: "Local Worker authority is no longer available.")
            }
            if call.toolName == "runCommand" {
                guard let commands else {
                    return .init(success: false, output: "Local Worker command authority is no longer available.")
                }
                return await self.performDeclaredCommand(
                    host: commands,
                    declarations: declarations,
                    call: call,
                    context: context
                )
            }
            if NativeAgentMutationOperation.toolNames.contains(call.toolName) {
                return await self.performMutation(host: workspaceHost, call: call, context: context)
            }
            return await workspaceHost.execute(call)
        })
    }

    func cancel() async {
        guard !cancelled else { return }
        cancelled = true
        let retained = host
        let retainedCommands = commandHost
        host = nil
        commandHost = nil
        if drainingCommandHost == nil { drainingCommandHost = retainedCommands }
        await retained?.revoke()
        await retainedCommands?.revoke()
    }

    func drain() async -> Bool {
        await cancel()
        let retainedCommands = drainingCommandHost
        let settled = await retainedCommands?.waitForSettlement() ?? true
        if settled, drainingCommandHost === retainedCommands { drainingCommandHost = nil }
        return settled
    }

    private func isActive(host candidate: NativeAgentWorkspaceHost) -> Bool {
        !cancelled && host === candidate
    }

    private func isActive(command candidate: NativeAgentCommandHost) -> Bool {
        !cancelled && commandHost === candidate
    }

    private func validateRunIdentity(
        checkout: NativeLocalWorkerPrivateCheckout,
        taskID: UUID,
        selection: ProjectSelectionContext
    ) throws {
        guard checkout.snapshot.taskID == taskID else { throw Failure.invalidCheckout }
        let candidate = RunIdentity(taskID: taskID, selection: selection, checkout: checkout.snapshot)
        if let runIdentity {
            guard runIdentity == candidate else { throw Failure.invalidCheckout }
        } else {
            runIdentity = candidate
        }
    }

    private func performDeclaredCommand(
        host: NativeAgentCommandHost,
        declarations: [String: NativeLocalWorkerTaskStore.ValidationCommand],
        call: NativeWorkspaceToolCall,
        context: NativeWorkspaceToolExecutionContext
    ) async -> NativeWorkspaceToolResult {
        var review: NativeAgentCommandReview?
        var executionStarted = false
        var nativeResult: NativeWorkspaceToolResult?
        do {
            guard call.grantID == host.grantID,
                  let declaration = declarations[call.arguments.commandID ?? ""] else {
                throw NativeAgentCommandFailure.invalidRequest
            }
            try call.arguments.validateDeclaredCommand(id: declaration.id)
            let prepared = try await host.prepare(
                command: declaration.command,
                workingDirectory: declaration.workingDirectory,
                timeoutSeconds: declaration.timeoutSeconds
            )
            review = prepared
            guard isActive(command: host), let fence = context.publicationFence,
                  fence.authorize(grantID: host.grantID), !Task.isCancelled else {
                throw NativeRuntimeError.cancelled
            }
            // Full Access is already a fresh native action, but the runtime's
            // balanced approval/execution state machine still records this
            // exact operation before any process is admitted.
            try await context.beginApproval()
            try await context.endApproval()
            guard isActive(command: host), fence.authorize(grantID: host.grantID),
                  !Task.isCancelled else {
                throw NativeRuntimeError.cancelled
            }
            try await context.beginExecution()
            executionStarted = true
            let outcome = await host.executeWithSettlement(reviewID: prepared.id, authorization: fence)
            // Register the opaque native settlement before parsing or returning
            // any result so runtime cancellation cannot discard process truth.
            let settlement = await MainActor.run {
                NativeAgentCommandAccessSettlement(
                    call: call,
                    publicationFence: fence,
                    process: outcome.settlement
                )
            }
            context.registerCommandSettlement(settlement)
            nativeResult = outcome.result
            try await context.endExecution()
            executionStarted = false
            return outcome.result
        } catch {
            if let review { await host.cancelPending(reviewID: review.id) }
            if let nativeResult { return nativeResult }
            if executionStarted { try? await context.endExecution() }
            return .init(success: false, output: "Local Worker could not execute the declared validation command.")
        }
    }

    private func performMutation(
        host: NativeAgentWorkspaceHost,
        call: NativeWorkspaceToolCall,
        context: NativeWorkspaceToolExecutionContext
    ) async -> NativeWorkspaceToolResult {
        var review: NativeAgentMutationReview?
        var approvalStarted = false
        do {
            let prepared = try await host.prepareMutation(call)
            review = prepared
            guard isActive(host: host), let fence = context.publicationFence,
                  fence.authorize(grantID: host.grantID) else {
                await host.cancelPendingMutation(reviewID: prepared.id)
                return .init(success: false, output: "Local Worker authority is no longer available.")
            }
            try await context.beginApproval()
            approvalStarted = true
            try await context.endApproval()
            approvalStarted = false
            guard isActive(host: host), fence.authorize(grantID: host.grantID),
                  !Task.isCancelled else {
                await host.cancelPendingMutation(reviewID: prepared.id)
                return .init(success: false, output: "Local Worker authority is no longer available.")
            }
            return await host.commitMutation(reviewID: prepared.id, authorization: fence)
        } catch {
            if approvalStarted { try? await context.endApproval() }
            if let review { await host.cancelPendingMutation(reviewID: review.id) }
            return .init(success: false, output: "Local Worker could not prepare the requested file change.")
        }
    }
}

/// One concrete Local Worker lease over an app-private checkout. It never opens
/// the selected source checkout and it never constructs a workspace host from a
/// durable path or approval mode. The retained `checkout` is the only filesystem
/// root supplied to the separately authorized binding owner.
actor NativeLocalWorkerCheckoutLease: NativeLocalWorkerWorktreeLease {
    enum Failure: Error, Equatable, Sendable {
        case invalidTask
        case staleSelection
        case staleWorktree
        case unsupportedCommands
        case alreadyClaimed
        case notClaimed
        case alreadyBound
        case cancelled
        case invalidBinding
        case staleCheckout
    }

    nonisolated let taskID: UUID
    nonisolated let selection: ProjectSelectionContext
    nonisolated let worktree: NativeLocalWorkerTaskStore.WorktreeSnapshot
    nonisolated let projectRevalidation: NativeLocalWorkerTaskStore.ProjectSnapshot.Revalidation

    private enum State: Equatable {
        case available
        case claiming
        case claimed
        case finalizing
        case cancelled
        case settled
    }

    private let task: NativeLocalWorkerTaskStore.Task
    private let checkout: NativeLocalWorkerPrivateCheckout
    private let bindingOwner: any NativeLocalWorkerAuthorizedWorkspaceBindingOwner
    private let orderedToolNames: [String]
    private var state: State = .available
    private var bindingRequested = false
    private var workspaceHost: NativeAgentWorkspaceHost?
    private var issuedFence: NativeWorkspacePublicationFence?
    /// A final observer is created exactly once from this retained checkout.
    /// It is retained through `drain()` when a fixed Git child cannot yet prove
    /// physical settlement.
    private var finalGitEvidence: NativeLocalWorkerFinalGitEvidenceOperation?

    init(
        task: NativeLocalWorkerTaskStore.Task,
        selection: ProjectSelectionContext,
        worktree: NativeLocalWorkerTaskStore.WorktreeSnapshot,
        checkout: NativeLocalWorkerPrivateCheckout,
        bindingOwner: any NativeLocalWorkerAuthorizedWorkspaceBindingOwner,
        projectRevalidation suppliedRevalidation: NativeLocalWorkerTaskStore.ProjectSnapshot.Revalidation? = nil
    ) throws {
        do {
            try task.validate()
        } catch {
            throw Failure.invalidTask
        }
        guard NativeLiteLLMQwenFamily.matching(task.model) == .qwen38,
              task.id == checkout.snapshot.taskID else {
            throw Failure.invalidTask
        }
        guard let projectRevalidation = try suppliedRevalidation
                ?? task.project.exactRevalidation(taskID: task.id, selection),
              (try? task.project.matches(taskID: task.id, selection,
                                         revalidation: projectRevalidation)) == true else {
            throw Failure.staleSelection
        }
        guard task.worktree == worktree,
              worktree.relativePath == ".",
              worktree.branch == NativeLocalWorkerTaskSnapshot.branchName(for: task.id),
              let witness = worktree.checkoutWitness,
              witness.matches(checkout.snapshot) else {
            throw Failure.staleWorktree
        }
        taskID = task.id
        self.selection = selection
        self.worktree = worktree
        self.projectRevalidation = projectRevalidation
        self.task = task
        self.checkout = checkout
        self.bindingOwner = bindingOwner
        orderedToolNames = task.scopeSnapshot.toolNames
    }

    func claim() async throws {
        guard state == .available else { throw Failure.alreadyClaimed }
        state = .claiming
        do {
            try validateInertWitnesses()
            try checkout.validate()
            try await bindingOwner.validate(
                checkout: checkout,
                taskID: taskID,
                selection: selection,
                orderedToolNames: orderedToolNames,
                validationCommands: task.validationCommands
            )
            guard state == .claiming else { throw Failure.cancelled }
            state = .claimed
        } catch {
            state = .cancelled
            await bindingOwner.cancel()
            _ = await bindingOwner.drain()
            throw mapValidationFailure(error)
        }
    }

    func validate() async throws {
        guard state == .claimed else {
            if state == .cancelled || state == .settled { throw Failure.cancelled }
            throw Failure.notClaimed
        }
        do {
            try validateInertWitnesses()
            try checkout.validate()
            try await bindingOwner.validate(
                checkout: checkout,
                taskID: taskID,
                selection: selection,
                orderedToolNames: orderedToolNames,
                validationCommands: task.validationCommands
            )
            guard state == .claimed else { throw Failure.cancelled }
        } catch {
            throw mapValidationFailure(error)
        }
    }

    func workspaceBinding() async throws -> NativeWorkspaceRunBinding {
        guard state == .claimed else {
            if state == .cancelled || state == .settled { throw Failure.cancelled }
            throw Failure.notClaimed
        }
        guard !bindingRequested else { throw Failure.alreadyBound }
        bindingRequested = true

        var openedHost: NativeAgentWorkspaceHost?
        do {
            try validateInertWitnesses()
            try checkout.validate()
            try await bindingOwner.validate(
                checkout: checkout,
                taskID: taskID,
                selection: selection,
                orderedToolNames: orderedToolNames,
                validationCommands: task.validationCommands
            )
            guard state == .claimed else { throw Failure.cancelled }

            let host = try NativeAgentWorkspaceHost(
                rootURL: checkout.root,
                allowsEditing: orderedToolNames.contains(where: NativeAgentMutationOperation.toolNames.contains),
                recoveryLocation: .applicationSupport
            )
            openedHost = host
            guard try hostMatchesCheckout(host),
                  orderedToolNames.filter({ $0 != "runCommand" }).allSatisfy(host.enabledToolNames.contains) else {
                throw Failure.invalidBinding
            }
            let authorized = try await bindingOwner.makeHandler(
                checkout: checkout,
                workspaceHost: host,
                taskID: taskID,
                selection: selection,
                orderedToolNames: orderedToolNames,
                validationCommands: task.validationCommands
            )
            guard authorized.orderedToolNames == orderedToolNames else {
                throw Failure.invalidBinding
            }

            // A binding factory may suspend while obtaining fresh authorization.
            // Recheck the retained descriptor/path pair after it returns and
            // before the binding can escape to the runtime.
            try checkout.validate()
            try await bindingOwner.validate(
                checkout: checkout,
                taskID: taskID,
                selection: selection,
                orderedToolNames: orderedToolNames,
                validationCommands: task.validationCommands
            )
            guard state == .claimed else { throw Failure.cancelled }
            let configuration = try NativeWorkspaceConfiguration(
                grantID: host.grantID,
                tools: orderedToolNames,
                projectName: checkout.root.lastPathComponent,
                declaredCommandIDs: orderedToolNames.contains("runCommand")
                    ? task.validationCommands.map(\.id)
                    : nil
            )
            let binding = try NativeWorkspaceRunBinding(
                configuration: configuration,
                handler: authorized.handler
            )
            workspaceHost = host
            issuedFence = binding.publicationFence
            return binding
        } catch {
            await openedHost?.revoke()
            state = .cancelled
            await bindingOwner.cancel()
            throw mapBindingFailure(error)
        }
    }

    func captureFinalGitEvidence() async -> NativeLocalWorkerGitEvidence.Outcome {
        guard state == .claimed || state == .finalizing else {
            return .failed(.checkoutUnavailable)
        }
        do {
            try validateInertWitnesses()
            try checkout.validate()
        } catch {
            return .failed(.checkoutUnavailable)
        }
        // Qwen's producer has already joined and acknowledged its runtime
        // cleanup before this API is callable. Seal and drain the workspace
        // bridge before admitting a fixed Git observer so no command or file
        // continuation can race the final status/diff capture.
        state = .finalizing
        issuedFence?.revoke()
        await workspaceHost?.revoke()
        await bindingOwner.cancel()
        guard await bindingOwner.drain() else {
            return .cleanupIncomplete(.cleanupIncomplete)
        }
        let operation: NativeLocalWorkerFinalGitEvidenceOperation
        if let finalGitEvidence {
            operation = finalGitEvidence
        } else {
            let created = NativeLocalWorkerFinalGitEvidenceOperation(checkout: checkout)
            finalGitEvidence = created
            operation = created
        }
        return await operation.result()
    }

    func cancel() async {
        guard state != .settled else { return }
        state = .cancelled
        issuedFence?.revoke()
        await workspaceHost?.revoke()
        await bindingOwner.cancel()
        await finalGitEvidence?.cancel()
    }

    func drain() async -> Bool {
        let gitSettled = await finalGitEvidence?.drain() ?? true
        let bindingSettled = await bindingOwner.drain()
        if gitSettled, bindingSettled {
            state = .settled
            issuedFence?.revoke()
            await workspaceHost?.revoke()
            await bindingOwner.cancel()
        }
        return gitSettled && bindingSettled
    }

    private func validateInertWitnesses() throws {
        guard task.id == taskID, task.id == checkout.snapshot.taskID else {
            throw Failure.invalidTask
        }
        guard (try? task.project.matches(taskID: task.id, selection,
                                         revalidation: projectRevalidation)) == true else {
            throw Failure.staleSelection
        }
        guard task.worktree == worktree,
              worktree.relativePath == ".",
              worktree.branch == NativeLocalWorkerTaskSnapshot.branchName(for: taskID),
              task.scopeSnapshot.toolNames == orderedToolNames,
              let witness = worktree.checkoutWitness,
              witness.matches(checkout.snapshot) else {
            throw Failure.staleWorktree
        }
    }

    private func hostMatchesCheckout(_ host: NativeAgentWorkspaceHost) throws -> Bool {
        var metadata = stat()
        guard fstat(checkout.descriptor, &metadata) == 0 else {
            throw Failure.staleCheckout
        }
        return host.rootIdentity == (try ProjectDescriptorIdentity(metadata: metadata).fileIdentity)
    }

    private func mapValidationFailure(_ error: Error) -> Failure {
        if let failure = error as? Failure { return failure }
        if error is NativeLocalWorkerPrivateCheckout.Failure ||
            error is NativeLocalWorkerTaskSnapshot.Failure {
            return .staleCheckout
        }
        return .invalidBinding
    }

    private func mapBindingFailure(_ error: Error) -> Failure {
        if let failure = error as? Failure { return failure }
        if error is NativeLocalWorkerPrivateCheckout.Failure ||
            error is NativeLocalWorkerTaskSnapshot.Failure {
            return .staleCheckout
        }
        return .invalidBinding
    }
}
