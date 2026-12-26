import Foundation

/// Admits one Local Worker task from an explicit, fresh project action. The
/// retained source lease verifies that the project is still the one the user
/// selected, but no source descriptor is ever passed to the worker host. The
/// worker receives only the task-private checkout reopened from its exact
/// durable inode witnesses.
///
/// This service is intentionally single-use. A Start or Resume action mints a
/// new service and a new source lease; a durable task cannot revive either one.
actor NativeLocalWorkerPrivateWorktreeService: NativeLocalWorkerWorktreeServing {
    enum Failure: Error, Equatable, Sendable {
        case unavailable
        case invalidTask
        case staleSelection
        case alreadyClaimed
        case cancelled
    }

    private enum State {
        case available
        case claiming
        case claimed(NativeLocalWorkerCheckoutLease)
        case cancelled(NativeLocalWorkerCheckoutLease?)
        case settled
    }

    private let sourceLease: any ProjectRepositoryReadLease
    private let privateParent: NativeLocalWorkerPrivateCheckoutParent
    private let deviceRebind: NativeLocalWorkerTaskStore.DeviceRebindAuthorization?
    /// The visible Start/Resume action supplies this fresh, non-persisted
    /// owner. A task's stored approval label can restrict an action, but can
    /// never reconstruct or silently upgrade an authorization owner.
    private let bindingOwner: any NativeLocalWorkerAuthorizedWorkspaceBindingOwner
    private var state: State = .available
    /// A failed source claim leaves cleanup with its original owner. Once the
    /// claim succeeds, this service becomes responsible for closing it only
    /// after the private checkout has drained.
    private var sourceClaimed = false

    init(sourceLease: any ProjectRepositoryReadLease,
         privateParent: NativeLocalWorkerPrivateCheckoutParent,
         bindingOwner: any NativeLocalWorkerAuthorizedWorkspaceBindingOwner,
         deviceRebind: NativeLocalWorkerTaskStore.DeviceRebindAuthorization? = nil) {
        self.sourceLease = sourceLease
        self.privateParent = privateParent
        self.bindingOwner = bindingOwner
        self.deviceRebind = deviceRebind
    }

    func worktreeLease(
        task: NativeLocalWorkerTaskStore.Task,
        selection: ProjectSelectionContext
    ) async throws -> any NativeLocalWorkerWorktreeLease {
        guard case .available = state else { throw Failure.alreadyClaimed }
        state = .claiming
        do {
            try task.validate()
            guard NativeLiteLLMQwenFamily.matching(task.model) == .qwen38,
                  task.scopeSnapshot.approvalMode == "fullAccess" else {
                throw Failure.invalidTask
            }
            guard sourceLease.selection == selection,
                  let witness = task.worktree.checkoutWitness else {
                throw Failure.staleSelection
            }
            try await sourceLease.claim()
            sourceClaimed = true
            try await sourceLease.validate()
            guard sourceLease.selection == selection else { throw Failure.staleSelection }
            guard let projectRevalidation = try task.project.revalidate(
                taskID: task.id,
                selection,
                sourceDescriptor: sourceLease.descriptor,
                recovery: deviceRebind
            ) else { throw Failure.staleSelection }
            try await sourceLease.validate()
            guard sourceLease.selection == selection else { throw Failure.staleSelection }
            try privateParent.validate()
            let checkout = try NativeLocalWorkerPrivateCheckout.reopen(
                parent: privateParent, taskID: task.id, witness: witness,
                deviceRebind: deviceRebind)
            let lease = try NativeLocalWorkerCheckoutLease(
                task: task,
                selection: selection,
                worktree: task.worktree,
                checkout: checkout,
                bindingOwner: bindingOwner,
                projectRevalidation: projectRevalidation
            )
            guard case .claiming = state else {
                await lease.cancel()
                _ = await lease.drain()
                throw Failure.cancelled
            }
            state = .claimed(lease)
            return Lease(service: self, taskID: task.id, selection: selection,
                         worktree: task.worktree, projectRevalidation: projectRevalidation)
        } catch {
            await closeSourceAfterFailedAdmission()
            throw map(error)
        }
    }

    private func claim(taskID: UUID, selection: ProjectSelectionContext,
                       worktree: NativeLocalWorkerTaskStore.WorktreeSnapshot) async throws {
        guard case .claimed(let lease) = state,
              lease.taskID == taskID, lease.selection == selection, lease.worktree == worktree else {
            throw Failure.cancelled
        }
        try await lease.claim()
    }

    private func validate(taskID: UUID, selection: ProjectSelectionContext,
                          worktree: NativeLocalWorkerTaskStore.WorktreeSnapshot) async throws {
        guard case .claimed(let lease) = state,
              lease.taskID == taskID, lease.selection == selection, lease.worktree == worktree else {
            throw Failure.cancelled
        }
        try await sourceLease.validate()
        try await lease.validate()
    }

    private func workspaceBinding(taskID: UUID, selection: ProjectSelectionContext,
                                  worktree: NativeLocalWorkerTaskStore.WorktreeSnapshot) async throws -> NativeWorkspaceRunBinding {
        guard case .claimed(let lease) = state,
              lease.taskID == taskID, lease.selection == selection, lease.worktree == worktree else {
            throw Failure.cancelled
        }
        try await sourceLease.validate()
        let binding = try await lease.workspaceBinding()
        // `workspaceBinding()` may suspend while its native host is opened.
        // A project/pane revocation in that interval must prevent the binding
        // from escaping to the model process.
        try await sourceLease.validate()
        guard case .claimed(let current) = state, current === lease else {
            throw Failure.cancelled
        }
        return binding
    }

    private func captureFinalGitEvidence(
        taskID: UUID,
        selection: ProjectSelectionContext,
        worktree: NativeLocalWorkerTaskStore.WorktreeSnapshot
    ) async -> NativeLocalWorkerGitEvidence.Outcome {
        guard case .claimed(let lease) = state,
              lease.taskID == taskID, lease.selection == selection, lease.worktree == worktree else {
            return .failed(.checkoutUnavailable)
        }
        // The final evidence reads only the private checkout. Revalidating the
        // source selection here would incorrectly turn a source-side move into
        // an authority to replace or abandon the already retained worker root.
        return await lease.captureFinalGitEvidence()
    }

    private func cancel(taskID: UUID, selection: ProjectSelectionContext,
                        worktree: NativeLocalWorkerTaskStore.WorktreeSnapshot) async {
        guard case .claimed(let lease) = state,
              lease.taskID == taskID, lease.selection == selection, lease.worktree == worktree else { return }
        state = .cancelled(lease)
        await lease.cancel()
    }

    private func drain(taskID: UUID, selection: ProjectSelectionContext,
                       worktree: NativeLocalWorkerTaskStore.WorktreeSnapshot) async -> Bool {
        let lease: NativeLocalWorkerCheckoutLease?
        switch state {
        case .claimed(let candidate) where candidate.taskID == taskID && candidate.selection == selection && candidate.worktree == worktree:
            state = .cancelled(candidate)
            await candidate.cancel()
            lease = candidate
        case .cancelled(let candidate) where candidate?.taskID == taskID && candidate?.selection == selection && candidate?.worktree == worktree:
            lease = candidate
        case .settled:
            return true
        default:
            return false
        }
        guard let lease, await lease.drain() else { return false }
        await closeClaimedSourceAfterDrain()
        state = .settled
        return true
    }

    private func closeSourceAfterFailedAdmission() async {
        switch state {
        case .claiming:
            state = .settled
            await closeClaimedSourceAfterDrain()
        case .claimed(let lease):
            state = .cancelled(lease)
            await lease.cancel()
            guard await lease.drain() else { return }
            await closeClaimedSourceAfterDrain()
            state = .settled
        default:
            break
        }
    }

    private func closeClaimedSourceAfterDrain() async {
        guard sourceClaimed else { return }
        await sourceLease.closeAfterDrain()
        sourceClaimed = false
    }

    private func map(_ error: Error) -> Failure {
        if let failure = error as? Failure { return failure }
        if error is NativeLocalWorkerTaskStore.StoreError { return .invalidTask }
        if error is NativeLocalWorkerPrivateCheckout.Failure ||
            error is NativeLocalWorkerPrivateCheckoutParent.Failure ||
            error is NativeLocalWorkerCheckoutLease.Failure { return .unavailable }
        return .unavailable
    }

    private final class Lease: NativeLocalWorkerWorktreeLease, @unchecked Sendable {
        let taskID: UUID
        let selection: ProjectSelectionContext
        let worktree: NativeLocalWorkerTaskStore.WorktreeSnapshot
        let projectRevalidation: NativeLocalWorkerTaskStore.ProjectSnapshot.Revalidation
        private let service: NativeLocalWorkerPrivateWorktreeService

        init(service: NativeLocalWorkerPrivateWorktreeService, taskID: UUID,
             selection: ProjectSelectionContext, worktree: NativeLocalWorkerTaskStore.WorktreeSnapshot,
             projectRevalidation: NativeLocalWorkerTaskStore.ProjectSnapshot.Revalidation) {
            self.service = service
            self.taskID = taskID
            self.selection = selection
            self.worktree = worktree
            self.projectRevalidation = projectRevalidation
        }

        func claim() async throws {
            try await service.claim(taskID: taskID, selection: selection, worktree: worktree)
        }

        func validate() async throws {
            try await service.validate(taskID: taskID, selection: selection, worktree: worktree)
        }

        func workspaceBinding() async throws -> NativeWorkspaceRunBinding {
            try await service.workspaceBinding(taskID: taskID, selection: selection, worktree: worktree)
        }

        func captureFinalGitEvidence() async -> NativeLocalWorkerGitEvidence.Outcome {
            await service.captureFinalGitEvidence(taskID: taskID, selection: selection, worktree: worktree)
        }

        func cancel() async {
            await service.cancel(taskID: taskID, selection: selection, worktree: worktree)
        }

        func drain() async -> Bool {
            await service.drain(taskID: taskID, selection: selection, worktree: worktree)
        }
    }
}
