import Foundation

/// A retained, live worker checkout. Production implementations are created by
/// the fixed-argv Local Worker Git provisioner, never from decoded task data or
/// a model-supplied path. The lease owns the private checkout through drain.
///
/// The first implementation deliberately separates admission from provisioning:
/// this type ensures that the only runtime binding used for a Local Worker is
/// rooted in the exact checkout already proved by a native provisioner. The
/// upcoming provisioner creates that checkout in Fusion-owned storage by cloning
/// the selected project read-only; it must not point this lease at the shared
/// integration checkout.
protocol NativeLocalWorkerWorktreeLease: Sendable {
    var taskID: UUID { get }
    var selection: ProjectSelectionContext { get }
    var worktree: NativeLocalWorkerTaskStore.WorktreeSnapshot { get }
    var projectRevalidation: NativeLocalWorkerTaskStore.ProjectSnapshot.Revalidation { get }

    /// Claims this exact native owner once before the store becomes running.
    func claim() async throws
    /// Rechecks the selected-project authority and private checkout witness.
    func validate() async throws
    /// Returns a fresh, checkout-rooted tool binding with exactly the task's
    /// durable tool list. The implementation must not retain a reusable grant.
    func workspaceBinding() async throws -> NativeWorkspaceRunBinding
    /// Captures one fixed-argv, no-network Git observation from this exact
    /// retained private checkout. Raw status and diff remain with the native
    /// observer; the caller receives only evidence for terminal settlement.
    /// A cleanup-incomplete result retains the original observer and blocks
    /// all replacement or retry work on this checkout.
    func captureFinalGitEvidence() async -> NativeLocalWorkerGitEvidence.Outcome
    /// Signals the retained owner; physical cleanup is reported by `drain()`.
    func cancel() async
    /// Joins children and preserves uncertain checkout evidence on false.
    func drain() async -> Bool
}

protocol NativeLocalWorkerWorktreeServing: Sendable {
    func worktreeLease(task: NativeLocalWorkerTaskStore.Task,
                       selection: ProjectSelectionContext) async throws -> any NativeLocalWorkerWorktreeLease
}

/// Owns one admitted Local Worker runtime binding. A task cannot be dispatched
/// directly from its durable record: a fresh project selection and a retained
/// private-checkout lease must be verified immediately before activation.
actor NativeLocalWorkerRunCoordinator {
    enum Failure: Error, Equatable {
        case activeRun
        case taskUnavailable
        case staleProjectSelection
        case staleWorktree
        case unavailable
    }

    /// One actor-owned answer prevents a rejected Stop from racing a provider
    /// recovery or finalization between separate state queries.
    enum CancellationRequestDisposition: Equatable, Sendable {
        case requested
        case settlementInProgress
        /// The exact run already released after a terminal or resumable
        /// settlement. A late UI Stop must observe it, never quarantine it.
        case settledElsewhere
        case unavailable
    }

    /// Provider loss and a user Stop arbitrate at the coordinator's one
    /// lifecycle boundary. The runtime owner must not infer that order from a
    /// provisional local flag while either operation is suspended.
    enum ProviderFailureDisposition: Equatable, Sendable {
        case resumable
        case cancellationRequested
        case unavailable
    }

    /// User Pause preserves the durable task and its private checkout for a
    /// later, freshly-authorized attempt. It is intentionally distinct from a
    /// provider failure and from terminal Cancel so presentation never turns a
    /// user choice into an untrusted runtime diagnosis.
    enum PauseDisposition: Equatable, Sendable {
        case paused
        case cancellationRequested
        case unavailable
    }

    /// The only persisted task facts that the runtime owner may use to prepare
    /// a Qwen prompt. This excludes raw command text, checkout paths, project
    /// grant material and worktree witnesses. Declared commands are represented
    /// by opaque IDs; their exact host definitions stay behind the lease.
    struct PromptContext: Equatable, Sendable {
        enum Mode: Equatable, Sendable {
            case execute
            case finalizeFromHistory
        }

        let taskID: UUID
        let model: String
        let brief: String
        let compactPlan: String
        let allowedPaths: [String]
        let orderedToolNames: [String]
        let declaredCommandIDs: [String]
        /// Host-derived execution state that may narrow a resumed model turn to
        /// an already-declared validation command. It never includes the raw
        /// command, checkout path, or untrusted provider output.
        let pendingValidationCommandIDs: [String]
        let hasDeliveredMutation: Bool
        /// A prior attempt's checkpoint is inert descriptive context. It is
        /// bound to the previous durable receipt prefix and never replays an
        /// operation or recreates project authority.
        let priorResumeCheckpoint: NativeLocalWorkerTaskStore.ResumeCheckpoint?
        let mode: Mode
        let completionEvidenceSummary: String?

        fileprivate init(task: NativeLocalWorkerTaskStore.Task) {
            taskID = task.id
            model = task.model
            brief = task.brief
            compactPlan = task.compactPlan
            allowedPaths = task.allowedPaths
            orderedToolNames = task.scopeSnapshot.toolNames
            declaredCommandIDs = task.validationCommands.map(\.id)
            let deliveredCommandIDs = Set(task.receipts.compactMap { receipt -> String? in
                guard receipt.kind == .command, receipt.delivery == .delivered else { return nil }
                return receipt.commandID
            })
            pendingValidationCommandIDs = task.validationCommands.map(\.id).filter {
                !deliveredCommandIDs.contains($0)
            }
            hasDeliveredMutation = task.receipts.contains {
                $0.kind == .mutation && $0.delivery == .delivered
            }
            priorResumeCheckpoint = task.resumeCheckpoint
            let completionOnly = NativeLocalWorkerTaskStore.canFinalizeFromTaskHistory(task)
            completionEvidenceSummary = completionOnly
                ? NativeLocalWorkerTaskStore.completionEvidenceSummary(for: task)
                : nil
            // Authority selection must not depend on presentation formatting.
            // If an eligible summary cannot be encoded, request preparation
            // fails closed rather than restoring project tools.
            mode = completionOnly ? .finalizeFromHistory : .execute
        }
    }

    final class Run: @unchecked Sendable {
        fileprivate enum Lifecycle: Equatable {
            case running
            /// The model producer and prepared runtime have settled and the
            /// receipt boundary is being frozen. Finalization owns the run
            /// before its first durable await, so Stop cannot race it into a
            /// cancellation transition after the runtime has returned.
            case finalizing
            /// A Stop has reserved this run, but its durable task record and
            /// native cancellation signal are still being established. Other
            /// terminal paths join this admission instead of interpreting its
            /// provisional state as a settled cancellation.
            case cancellationAdmitting
            case cancellationRequested
            case settling
            /// The task remains quarantined after an attempted native drain
            /// failed or after the drain settled but its durable cancellation
            /// record could not be committed. It blocks every successor while
            /// allowing the same retained owner to make one explicit retry.
            case cancellationDrainFailed
            case released
        }

        let taskID: UUID
        let attempt: Int
        let binding: NativeWorkspaceRunBinding
        let promptContext: PromptContext
        let modelRoute: NativeLocalWorkerModelRoute?
        fileprivate let lease: any NativeLocalWorkerWorktreeLease
        /// Read and written only by the owning coordinator actor. It closes
        /// re-entrant cancellation/settlement calls before either one awaits a
        /// physical owner, so a late predecessor can never clear a successor.
        fileprivate var lifecycle: Lifecycle = .running
        fileprivate var cancellationAdmissionWaiters: [CheckedContinuation<CancellationRequestDisposition, Never>] = []

        fileprivate init(task: NativeLocalWorkerTaskStore.Task,
                         promptContext: PromptContext,
                         binding: NativeWorkspaceRunBinding,
                         lease: any NativeLocalWorkerWorktreeLease) {
            taskID = task.id
            attempt = task.attempt
            modelRoute = task.modelRoute
            self.promptContext = promptContext
            self.binding = binding
            self.lease = lease
        }
    }

    private let store: NativeLocalWorkerTaskStore
    private let worktrees: any NativeLocalWorkerWorktreeServing
    private var active: Run?
    /// Reserved synchronously before any authority-minting suspension. A
    /// second Start must never obtain a private checkout while the first is
    /// still proving its task, project selection, or workspace binding.
    private var startingID: UUID?

    init(store: NativeLocalWorkerTaskStore, worktrees: any NativeLocalWorkerWorktreeServing) {
        self.store = store
        self.worktrees = worktrees
    }

    /// Performs all live authority checks before the task is recorded as
    /// running. A failure leaves a ready/interrupted task resumable; it never
    /// grants a model a path to the shared checkout.
    func start(taskID: UUID, revalidatedSelection: ProjectSelectionContext) async throws -> Run {
        guard active == nil, startingID == nil else { throw Failure.activeRun }
        let admissionID = UUID()
        startingID = admissionID
        defer {
            if startingID == admissionID { startingID = nil }
        }
        let task = try await currentTask(taskID)
        guard NativeLiteLLMQwenFamily.matching(task.model) == .qwen38,
              [.ready, .interrupted, .pausedNeedsRevalidation].contains(task.phase),
              !task.requiresNativeSettlement else {
            throw Failure.staleProjectSelection
        }

        let lease: any NativeLocalWorkerWorktreeLease
        do {
            lease = try await worktrees.worktreeLease(task: task, selection: revalidatedSelection)
            try await lease.claim()
            try await lease.validate()
        } catch {
            throw Failure.unavailable
        }

        guard lease.taskID == task.id,
              lease.selection == revalidatedSelection,
              lease.worktree == task.worktree,
              (try? task.project.matches(
                taskID: task.id,
                revalidatedSelection,
                revalidation: lease.projectRevalidation
              )) == true else {
            await lease.cancel()
            _ = await lease.drain()
            throw Failure.staleWorktree
        }

        let started: NativeLocalWorkerTaskStore.Task
        do {
            // The worker may have taken time to open a checkout; validate its
            // retained identities again immediately before committing the task
            // transition. No binding or model process exists before this point.
            try await lease.validate()
            started = try await store.beginAfterFreshRevalidation(taskID: task.id)
        } catch {
            await lease.cancel()
            _ = await lease.drain()
            throw Failure.unavailable
        }

        do {
            try await lease.validate()
            let rawBinding = try await lease.workspaceBinding()
            let execution = try NativeLocalWorkerExecution(
                store: store,
                activeTask: started,
                revalidatedSelection: revalidatedSelection,
                projectRevalidation: lease.projectRevalidation
            )
            let binding = try await execution.attaching(to: rawBinding)
            // Build the prompt only from the atomically admitted task. A prior
            // snapshot taken before the lease awaits could lose a checkpoint
            // re-bound during the fresh authorization transition.
            let promptContext = PromptContext(task: started)
            if promptContext.mode == .finalizeFromHistory {
                // The retained checkout remains necessary for fixed native Git
                // observation, but its freshly created workspace capability is
                // deliberately dead before any provider request can exist.
                binding.cancellationIntent.cancel()
                binding.publicationFence.revoke()
            }
            let run = Run(task: started, promptContext: promptContext, binding: binding, lease: lease)
            active = run
            startingID = nil
            return run
        } catch {
            // Once the task is running, retain the attempted lease through its
            // physical drain and make the failed binding explicit in its durable
            // task state. It must never be silently returned to ready.
            await lease.cancel()
            let settled = await lease.drain()
            if settled {
                try? await store.pauseNeedsRevalidation(
                    taskID: started.id,
                    attempt: started.attempt,
                    reason: "Local Worker checkout binding could not be admitted. Revalidate before retrying."
                )
            } else {
                try? await store.interrupt(
                    taskID: started.id,
                    attempt: started.attempt,
                    reason: "Local Worker checkout cleanup is incomplete. Inspect retained evidence before retrying.",
                    requiresNativeSettlement: true
                )
            }
            throw Failure.unavailable
        }
    }

    /// Starts cancellation for only the currently retained task. This seals the
    /// workspace binding and tells the checkout owner to stop accepting native
    /// work, but deliberately does *not* drain or settle the task. A production
    /// model owner must first prove that its exact prepared runtime has stopped
    /// before calling `settleCancellation`; otherwise a private checkout could
    /// be released while Qwen still owns a tool continuation.
    func requestCancellationDisposition(run: Run) async -> CancellationRequestDisposition {
        guard active === run else {
            return run.lifecycle == .released ? .settledElsewhere : .unavailable
        }
        guard run.lifecycle == .running else {
            switch run.lifecycle {
            case .finalizing, .settling, .cancellationAdmitting:
                return .settlementInProgress
            case .released:
                return .settledElsewhere
            case .running, .cancellationRequested, .cancellationDrainFailed:
                return .unavailable
            }
        }
        // Reserve the transition before the durable write awaits. `release`
        // and a duplicate request must not race this exact live checkout.
        run.lifecycle = .cancellationAdmitting
        do {
            try await store.requestCancellation(taskID: run.taskID, attempt: run.attempt)
        } catch {
            if active === run, run.lifecycle == .cancellationAdmitting {
                run.lifecycle = .running
            }
            resolveCancellationAdmission(run: run, with: .unavailable)
            return .unavailable
        }
        guard active === run, run.lifecycle == .cancellationAdmitting else {
            resolveCancellationAdmission(run: run, with: .unavailable)
            return .unavailable
        }
        run.binding.cancellationIntent.cancel()
        run.binding.publicationFence.revoke()
        await run.lease.cancel()
        guard active === run, run.lifecycle == .cancellationAdmitting else {
            resolveCancellationAdmission(run: run, with: .unavailable)
            return .unavailable
        }
        run.lifecycle = .cancellationRequested
        resolveCancellationAdmission(run: run, with: .requested)
        return .requested
    }

    /// Compatibility shorthand for callers that only need to know whether Stop
    /// acquired cancellation. Runtime owners that must distinguish a late Stop
    /// from an unavailable owner use `requestCancellationDisposition`.
    @discardableResult
    func requestCancellation(run: Run) async -> Bool {
        await requestCancellationDisposition(run: run) == .requested
    }

    /// A finalizing run has already joined its model producer and reserved the
    /// fixed Git-evidence path. Tests and presentation may observe that state,
    /// but cannot use it to revoke the retained checkout.
    func isFinalizing(run: Run) -> Bool {
        active === run && run.lifecycle == .finalizing
    }

    /// Converts an unexpected provider/runtime stream failure into a resumable
    /// task only after the caller has joined and acknowledged the exact prepared
    /// runtime. The interrupted record is saved before the private checkout is
    /// drained, so a process loss during that drain cannot recreate authority
    /// from a copied journal. A successful native settlement then promotes only
    /// this exact task to fresh-revalidation pause; it never restores its old
    /// workspace binding or checkout.
    @discardableResult
    func settleProviderFailure(
        run: Run,
        reason: String = "Local Worker provider connection ended. Revalidate before resuming."
    ) async -> ProviderFailureDisposition {
        guard active === run else { return .unavailable }
        if run.lifecycle == .cancellationAdmitting {
            let admission = await awaitCancellationAdmission(run: run)
            return admission == .requested ? .cancellationRequested : .unavailable
        }
        guard run.lifecycle == .running else {
            return run.lifecycle == .cancellationRequested ? .cancellationRequested : .unavailable
        }
        run.lifecycle = .settling

        do {
            try await store.interrupt(
                taskID: run.taskID,
                attempt: run.attempt,
                reason: reason,
                requiresNativeSettlement: true
            )
        } catch {
            // The runtime is already joined, but a durable interruption could
            // not be recorded. Retain this exact owner rather than admitting a
            // successor against uncertain task evidence.
            run.binding.cancellationIntent.cancel()
            run.binding.publicationFence.revoke()
            await run.lease.cancel()
            run.lifecycle = .cancellationDrainFailed
            return .unavailable
        }

        guard active === run, run.lifecycle == .settling else { return .unavailable }
        run.binding.cancellationIntent.cancel()
        run.binding.publicationFence.revoke()
        await run.lease.cancel()

        let settled = await run.lease.drain()
        guard active === run, run.lifecycle == .settling else { return .unavailable }
        guard settled else {
            // `interrupt` already persisted the exact native-settlement
            // barrier. Keep the retained owner until a human can inspect it.
            run.lifecycle = .cancellationDrainFailed
            return .unavailable
        }

        do {
            try await store.confirmNativeSettlement(
                taskID: run.taskID,
                attempt: run.attempt,
                reason: reason
            )
            guard active === run, run.lifecycle == .settling else { return .unavailable }
            run.lifecycle = .released
            active = nil
            return .resumable
        } catch {
            // The checkout is physically settled but its durable pause was not
            // proven. Retain the owner and the earlier interruption barrier;
            // a fresh process must not infer deletion or resume authority.
            run.lifecycle = .cancellationDrainFailed
            return .unavailable
        }
    }

    /// Pauses an exact joined runtime before it can retain or replay any
    /// workspace authority. The task is durably interrupted before checkout
    /// drain, then promoted only after that same retained lease settles. A
    /// concurrent terminal Cancel wins only when it already admitted first.
    @discardableResult
    func settlePause(
        run: Run,
        reason: String = "Paused by the user. Revalidate before resuming."
    ) async -> PauseDisposition {
        guard active === run else { return .unavailable }
        if run.lifecycle == .cancellationAdmitting {
            let admission = await awaitCancellationAdmission(run: run)
            return admission == .requested ? .cancellationRequested : .unavailable
        }
        guard run.lifecycle == .running else {
            return run.lifecycle == .cancellationRequested ? .cancellationRequested : .unavailable
        }
        run.lifecycle = .settling

        do {
            try await store.interrupt(
                taskID: run.taskID,
                attempt: run.attempt,
                reason: reason,
                requiresNativeSettlement: true
            )
        } catch {
            run.binding.cancellationIntent.cancel()
            run.binding.publicationFence.revoke()
            await run.lease.cancel()
            run.lifecycle = .cancellationDrainFailed
            return .unavailable
        }

        guard active === run, run.lifecycle == .settling else { return .unavailable }
        run.binding.cancellationIntent.cancel()
        run.binding.publicationFence.revoke()
        await run.lease.cancel()

        let settled = await run.lease.drain()
        guard active === run, run.lifecycle == .settling else { return .unavailable }
        guard settled else {
            run.lifecycle = .cancellationDrainFailed
            return .unavailable
        }

        do {
            try await store.confirmNativeSettlement(
                taskID: run.taskID,
                attempt: run.attempt,
                reason: reason
            )
            guard active === run, run.lifecycle == .settling else { return .unavailable }
            run.lifecycle = .released
            active = nil
            return .paused
        } catch {
            run.lifecycle = .cancellationDrainFailed
            return .unavailable
        }
    }

    /// The provider-loss path must wait until a concurrent Stop has either
    /// completed durable admission or failed. This is intentionally scoped to
    /// one retained `Run`; it never creates a reusable cancellation authority.
    private func awaitCancellationAdmission(run: Run) async -> CancellationRequestDisposition {
        guard active === run, run.lifecycle == .cancellationAdmitting else {
            return run.lifecycle == .released ? .settledElsewhere : .unavailable
        }
        return await withCheckedContinuation { continuation in
            run.cancellationAdmissionWaiters.append(continuation)
        }
    }

    private func resolveCancellationAdmission(run: Run, with disposition: CancellationRequestDisposition) {
        let waiters = run.cancellationAdmissionWaiters
        run.cancellationAdmissionWaiters.removeAll()
        for waiter in waiters { waiter.resume(returning: disposition) }
    }

    /// Drains the checkout only after the caller has already joined the exact
    /// model reservation. A failed drain keeps the run attached and durable
    /// evidence quarantined; no later task can reuse that private checkout.
    @discardableResult
    func settleCancellation(run: Run, reason: String = "Local Worker task was cancelled.") async -> Bool {
        if active === run, run.lifecycle == .cancellationAdmitting {
            // A completed producer can finish cleanup while Stop is still
            // persisting its intent. Join the exact admission instead of
            // abandoning this owner in a durable-but-undrained cancelling
            // state. Only a fully admitted cancellation reaches the drain.
            guard await awaitCancellationAdmission(run: run) == .requested else { return false }
        }
        guard active === run,
              run.lifecycle == .cancellationRequested || run.lifecycle == .cancellationDrainFailed else { return false }
        let retryingAfterFailure = run.lifecycle == .cancellationDrainFailed
        run.lifecycle = .settling
        let settled = await run.lease.drain()
        // No next run can be admitted while this exact run is retained, but
        // recheck anyway after the drain suspension. A duplicate settlement or
        // a future lifecycle change must never clear whichever owner is current.
        guard active === run, run.lifecycle == .settling else { return false }
        if settled {
            do {
                if retryingAfterFailure {
                    try await store.confirmCancellationAfterNativeSettlement(
                        taskID: run.taskID, attempt: run.attempt, reason: reason)
                } else {
                    try await store.settleCancellation(taskID: run.taskID, attempt: run.attempt, reason: reason)
                }
            } catch {
                // The checkout is physically settled, but the task record did
                // not prove terminal persistence. Retain this run so no later
                // task can reuse its evidence or silently claim completion.
                try? await store.interrupt(
                    taskID: run.taskID,
                    attempt: run.attempt,
                    reason: "Cancellation settled the checkout but Fusion could not save the terminal task state. Inspect retained evidence before retrying.",
                    requiresNativeSettlement: true
                )
                run.lifecycle = .cancellationDrainFailed
                return false
            }
            guard active === run, run.lifecycle == .settling else { return false }
            let current = try? await currentTask(run.taskID)
            if current?.requiresNativeSettlement == true {
                // A command or runtime bridge has not yet proved its own
                // settlement. The checkout owner stays quarantined rather
                // than allowing a task to resume or a successor to start.
                run.lifecycle = .cancellationDrainFailed
                return false
            }
            run.lifecycle = .released
            active = nil
        } else {
            try? await store.interrupt(
                taskID: run.taskID,
                attempt: run.attempt,
                reason: "Cancellation could not prove Local Worker checkout cleanup. Inspect retained evidence before retrying.",
                requiresNativeSettlement: true
            )
            run.lifecycle = .cancellationDrainFailed
            // Keep `active` so another task cannot reuse this task's checkout.
        }
        return settled
    }

    /// Compatibility convenience for callers that own no separate model
    /// process. Production Local Worker execution must use the two-stage
    /// request/settle sequence around its prepared runtime cleanup.
    @discardableResult
    func cancel(run: Run, reason: String = "Local Worker task was cancelled.") async -> Bool {
        guard await requestCancellation(run: run) else { return false }
        return await settleCancellation(run: run, reason: reason)
    }

    /// Freezes the current delivered tool-receipt prefix only after the model
    /// producer has returned. It does not release the runtime, workspace or
    /// checkout; the caller must still prove their cleanup before final Git
    /// evidence can be captured.
    func beginFinalization(run: Run) async throws -> NativeLocalWorkerTaskStore.Finalization {
        guard active === run, run.lifecycle == .running else { throw Failure.unavailable }
        run.lifecycle = .finalizing
        do {
            let finalization = try await store.beginFinalization(
                taskID: run.taskID,
                attempt: run.attempt,
                completionOnly: run.promptContext.mode == .finalizeFromHistory
            )
            guard active === run, run.lifecycle == .finalizing else { throw Failure.unavailable }
            return finalization
        } catch {
            if active === run, run.lifecycle == .finalizing { run.lifecycle = .running }
            throw error
        }
    }

    /// Captures review evidence only from the retained worktree. The concrete
    /// lease seals and drains the workspace bridge before it starts its fixed
    /// no-network observer, preventing a late tool continuation from racing
    /// the captured status and diff.
    func captureFinalGitEvidence(
        run: Run
    ) async -> NativeLocalWorkerGitEvidence.Outcome {
        guard active === run, run.lifecycle == .finalizing else {
            return .failed(.checkoutUnavailable)
        }
        return await run.lease.captureFinalGitEvidence()
    }

    /// Retires a failed final-evidence attempt without treating finalization as
    /// an ordinary user Stop. The durable interruption is written before the
    /// exact private owner is drained; a failed drain remains quarantined.
    /// When cleanup is proven, the task becomes resumable only after fresh
    /// project revalidation.
    @discardableResult
    func settleFinalizationFailure(
        run: Run,
        reason: String
    ) async -> Bool {
        guard active === run, run.lifecycle == .finalizing else { return false }
        run.lifecycle = .settling
        do {
            try await store.interrupt(
                taskID: run.taskID,
                attempt: run.attempt,
                reason: reason,
                requiresNativeSettlement: true
            )
        } catch {
            run.lifecycle = .cancellationDrainFailed
            return false
        }

        guard active === run, run.lifecycle == .settling else { return false }
        run.binding.cancellationIntent.cancel()
        run.binding.publicationFence.revoke()
        await run.lease.cancel()
        let settled = await run.lease.drain()
        guard active === run, run.lifecycle == .settling else { return false }
        guard settled else {
            run.lifecycle = .cancellationDrainFailed
            return false
        }

        do {
            try await store.confirmNativeSettlement(
                taskID: run.taskID,
                attempt: run.attempt,
                reason: reason
            )
            guard active === run, run.lifecycle == .settling else { return false }
            run.lifecycle = .released
            active = nil
            return true
        } catch {
            run.lifecycle = .cancellationDrainFailed
            return false
        }
    }

    /// Records terminal state only after the caller has joined and acknowledged
    /// the exact prepared runtime and obtained evidence from the fixed private
    /// checkout observer. Native checkout drain precedes the durable terminal
    /// transition, so a journal cannot claim success while a task child still
    /// owns write or Git authority.
    @discardableResult
    func settleFinalization(
        run: Run,
        finalization: NativeLocalWorkerTaskStore.Finalization,
        git: NativeLocalWorkerGitEvidence.Evidence,
        untrustedNarrative: String
    ) async -> NativeLocalWorkerTaskStore.Task? {
        guard active === run, run.lifecycle == .finalizing else { return nil }
        run.lifecycle = .settling
        let settled = await run.lease.drain()
        guard active === run, run.lifecycle == .settling else { return nil }
        guard settled else {
            try? await store.interrupt(
                taskID: run.taskID,
                attempt: run.attempt,
                reason: "Local Worker final review cleanup is incomplete. Inspect retained evidence before retrying.",
                requiresNativeSettlement: true
            )
            run.lifecycle = .cancellationDrainFailed
            return nil
        }
        do {
            let terminal = try await store.commitFinalization(
                taskID: run.taskID,
                attempt: run.attempt,
                finalization: finalization,
                git: git,
                untrustedNarrative: untrustedNarrative
            )
            guard active === run, run.lifecycle == .settling else { return nil }
            run.lifecycle = .released
            active = nil
            return terminal
        } catch {
            // The physical owner has settled but the terminal write is
            // uncertain. Preserve this exact coordinator owner and block every
            // successor rather than retrying a possibly committed transaction.
            try? await store.interrupt(
                taskID: run.taskID,
                attempt: run.attempt,
                reason: "Local Worker review settled but Fusion could not save terminal evidence. Inspect retained evidence before retrying.",
                requiresNativeSettlement: true
            )
            run.lifecycle = .cancellationDrainFailed
            return nil
        }
    }

    /// Retains the current checkout after an exact prepared runtime or fixed
    /// Git observer cannot prove ownership cleanup. This is intentionally a
    /// one-way quarantine: it never releases the lease or admits a successor.
    func quarantineRuntimeOwnership(
        run: Run,
        reason: String
    ) async {
        guard active === run, run.lifecycle != .released else { return }
        try? await store.interrupt(
            taskID: run.taskID,
            attempt: run.attempt,
            reason: reason,
            requiresNativeSettlement: true
        )
        run.lifecycle = .cancellationDrainFailed
    }

    /// The future runtime calls this after it durably records final status, diff
    /// and test evidence. It only releases an owner after its physical drain.
    @discardableResult
    func release(run: Run) async -> Bool {
        guard active === run, run.lifecycle == .running else { return false }
        run.lifecycle = .settling
        let settled = await run.lease.drain()
        guard active === run, run.lifecycle == .settling else { return false }
        if settled {
            run.lifecycle = .released
            active = nil
        }
        return settled
    }

    private func currentTask(_ id: UUID) async throws -> NativeLocalWorkerTaskStore.Task {
        let tasks = try await store.tasks()
        guard let task = tasks.first(where: { $0.id == id }) else {
            throw Failure.taskUnavailable
        }
        return task
    }
}
