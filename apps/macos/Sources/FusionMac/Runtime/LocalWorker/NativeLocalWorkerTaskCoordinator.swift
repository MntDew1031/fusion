import Foundation
import Observation

/// App-lifetime owner for persisted Local Worker tasks. A visible Start/Resume
/// action mints one fresh source scope, then this owner retains the complete
/// native runtime lifetime through terminal settlement or a quarantine.
@MainActor
@Observable
final class NativeLocalWorkerTaskCoordinator {
    enum Availability: Equatable {
        case ready
        /// A prior journal failed its exact inode or schema validation. It is
        /// deliberately retained without being read as task authority; new
        /// work starts in a separate, freshly bound journal.
        case recovered(String)
        case unavailable(String)
    }

    private static let primaryTaskStoreName = "tasks"
    private static let recoveredTaskStoreName = "tasks-v2"

    /// Fixed, non-sensitive presentation for a settled provisioning attempt.
    /// The operation failure is intentionally more precise than the UI needs,
    /// but collapsing every failure into one sentence makes an actionable
    /// retry indistinguishable from a Git-baseline or durability failure.
    struct ProvisioningFailurePresentation: Equatable {
        let diagnosticStage: String
        let message: String
    }

    /// Native-authoritative, per-attempt action telemetry. It is deliberately
    /// transient: task receipts remain the durable record of completed work.
    struct WorkspaceActionUsage: Equatable {
        let usedCalls: Int
        let remainingCalls: Int

        init?(usedCalls: Int, remainingCalls: Int) {
            guard (1...NativeWorkspaceToolLimits.maximumCalls).contains(usedCalls),
                  (0..<NativeWorkspaceToolLimits.maximumCalls).contains(remainingCalls),
                  usedCalls + remainingCalls == NativeWorkspaceToolLimits.maximumCalls else { return nil }
            self.usedCalls = usedCalls
            self.remainingCalls = remainingCalls
        }
    }

    static func provisioningFailurePresentation(
        for failure: NativeLocalWorkerProvisioningOperation.Failure,
        terminalStage: String
    ) -> ProvisioningFailurePresentation {
        let stage = safeProvisioningFailureStage(terminalStage)
        let diagnosticStage = "provisioning-failed-\(stage)"
        switch failure {
        case .cancelled:
            return .init(
                diagnosticStage: "cancelled",
                message: "Local Worker task preparation was cancelled. The selected project was not changed."
            )
        case .timedOut:
            return .init(
                diagnosticStage: diagnosticStage,
                message: "Fusion could not finish preparing the isolated task in time while \(safeProvisioningFailureStep(stage)). The selected project was not changed."
            )
        case .sourceUnavailable:
            return .init(
                diagnosticStage: "source-read-unavailable",
                message: "Fusion lost read access to the selected project while preparing this task. The selected project was not changed."
            )
        case .privateCheckoutUnavailable:
            return .init(
                diagnosticStage: diagnosticStage,
                message: stage == "snapshot-source"
                    ? "Fusion could not create the isolated task snapshot. The selected project was not changed."
                    : "Fusion could not verify the isolated task checkout. The selected project was not changed."
            )
        case .unsupportedGit:
            return .init(
                diagnosticStage: diagnosticStage,
                message: stage == "discover-git"
                    ? "Fusion could not verify the required local Git tool. The selected project was not changed."
                    : "Fusion could not prepare local Git for the isolated task. The selected project was not changed."
            )
        case .gitExecutionFailed:
            return .init(
                diagnosticStage: diagnosticStage,
                message: stage == "create-branch"
                    ? "Fusion could not create the isolated task's private Git branch. The selected project was not changed."
                    : "Fusion could not create the isolated task's Git baseline. The selected project was not changed."
            )
        case .malformedGitEvidence:
            return .init(
                diagnosticStage: diagnosticStage,
                message: "Fusion could not verify the isolated task's Git baseline evidence. The selected project was not changed."
            )
        case .commitUncertain:
            return .init(
                diagnosticStage: "commit-uncertain",
                message: "Fusion could not determine whether this task record was saved. The private checkout was retained; review the queue before creating another task. The selected project was not changed."
            )
        case .cleanupIncomplete:
            return .init(
                diagnosticStage: "cleanup-incomplete",
                message: "Fusion could not prove worker cleanup. The private artifact was retained for review; the selected project was not changed."
            )
        case .invalidRequest:
            return .init(
                diagnosticStage: "invalid-task-request",
                message: "Fusion could not validate this Local Worker task configuration. The selected project was not changed."
            )
        }
    }

    /// `NativeLocalWorkerProvisioningOperation` emits only these fixed phase
    /// names. Normalize before presentation so neither future internal names
    /// nor any unexpected value can become user-visible diagnostics.
    private static func safeProvisioningFailureStage(_ value: String) -> String {
        switch value {
        case "validate-request", "claim-source", "snapshot-source", "retain-checkout",
             "prepare-scratch", "discover-git", "prepare-git", "create-branch",
             "capture-head", "capture-status", "capture-diff", "prepare-durable-task",
             "clean-scratch", "persist-task":
            value
        default:
            "unknown"
        }
    }

    private static func safeProvisioningFailureStep(_ stage: String) -> String {
        switch stage {
        case "validate-request": "validating the task"
        case "claim-source": "claiming approved project access"
        case "snapshot-source": "creating its private snapshot"
        case "retain-checkout": "validating its private checkout"
        case "prepare-scratch": "preparing local Git support"
        case "discover-git": "verifying the local Git tool"
        case "prepare-git": "preparing the local Git sandbox"
        case "create-branch": "creating its private Git branch"
        case "capture-head", "capture-status", "capture-diff": "recording its Git baseline"
        case "prepare-durable-task", "persist-task": "saving the task"
        case "clean-scratch": "cleaning task setup"
        default: "preparing the private task"
        }
    }

    private final class ProvisioningOwner {
        let source: NativeLocalWorkerProvisioningSource
        let operation: NativeLocalWorkerProvisioningOperation

        init(source: NativeLocalWorkerProvisioningSource,
             operation: NativeLocalWorkerProvisioningOperation) {
            self.source = source
            self.operation = operation
        }
    }

    /// Retains every non-persisted capability needed by one active attempt. It
    /// deliberately contains the pane source scope as well as its lease: a
    /// lease alone cannot keep pane/project revocation semantics alive.
    private final class RuntimeOwner {
        let id: UUID
        let paneID: UUID
        let taskID: UUID
        let source: NativeLocalWorkerRuntimeSource
        let driver: any NativeLocalWorkerRuntimeDriving

        init(id: UUID, paneID: UUID, taskID: UUID,
             source: NativeLocalWorkerRuntimeSource,
             driver: any NativeLocalWorkerRuntimeDriving) {
            self.id = id; self.paneID = paneID; self.taskID = taskID
            self.source = source; self.driver = driver
        }
    }

    /// Crosses the detached runtime event boundary without making a SwiftUI
    /// owner or a private checkout capability Sendable. It retains only the
    /// session identity and a weak presentation reference.
    private final class RuntimeCallbacks: @unchecked Sendable {
        weak var owner: NativeLocalWorkerTaskCoordinator?
        let runtimeID: UUID

        init(owner: NativeLocalWorkerTaskCoordinator, runtimeID: UUID) {
            self.owner = owner; self.runtimeID = runtimeID
        }

        func record(_ event: NativeRuntimeEvent) async {
            let deliveredTask: UUID? = await MainActor.run { [weak self] in
                guard let self, let owner = self.owner,
                      owner.runtimeOwner?.id == self.runtimeID,
                      let taskID = owner.runtimeOwner?.taskID else { return nil }
                owner.appendRuntimeLog(NativeLocalWorkerTaskCoordinator.runtimeEventLabel(event), taskID: taskID)
                if case let .workspaceToolActivity(_, _, usedCalls, remainingCalls) = event,
                   let usage = WorkspaceActionUsage(usedCalls: usedCalls, remainingCalls: remainingCalls) {
                    owner.workspaceActionUsage[taskID] = usage
                }
                if case .toolReceiptDelivered = event { return taskID }
                return nil
            }
            if let deliveredTask {
                await MainActor.run { [weak self] in
                    guard let self, let owner = self.owner else { return }
                    Task { @MainActor in
                        await owner.refreshDeliveredReceipt(taskID: deliveredTask, runtimeID: self.runtimeID)
                    }
                }
            }
        }

        func finish(_ completion: NativeLocalWorkerRuntimeOwner.Completion) async {
            await MainActor.run { [weak self] in
                guard let self, let owner = self.owner,
                      let runtimeOwner = owner.runtimeOwner,
                      runtimeOwner.id == self.runtimeID else { return }
                Task { @MainActor in
                    await owner.runtimeFinished(runtimeOwner, completion: completion)
                }
            }
        }

        func contextProofChanged(retirementFailed: Bool) async {
            await MainActor.run { [weak self] in
                guard let self, let owner = self.owner,
                      let runtimeOwner = owner.runtimeOwner, runtimeOwner.id == self.runtimeID else { return }
                let message = retirementFailed
                    ? "The request hit a context limit. Fusion is using its conservative budget, but could not save that change. Verify Context Capacity again before sending larger requests."
                    : "The request hit a context limit. Fusion withdrew its verification and returned to the conservative budget. Verify Context Capacity again before sending larger requests."
                owner.errorMessage = message
                owner.appendRuntimeLog(message, taskID: runtimeOwner.taskID)
            }
        }
    }

    private(set) var availability: Availability
    private(set) var tasks: [NativeLocalWorkerTaskStore.Task] = []
    private(set) var diagnosticStage = "idle"
    private(set) var errorMessage: String?
    /// Bounded, native event categories for the visible worker queue. Model
    /// prose, file bytes, grants, checkout paths and credentials never enter it.
    private(set) var runtimeLog: [UUID: [String]] = [:]
    private(set) var workspaceActionUsage: [UUID: WorkspaceActionUsage] = [:]

    /// The budget outcome is persisted as the same fixed terminal reason that
    /// survives a relaunch. Per-action counts stay transient and are cleared
    /// with their runtime owner.
    func callBudgetWasExhausted(for task: NativeLocalWorkerTaskStore.Task) -> Bool {
        guard [.ready, .interrupted, .pausedNeedsRevalidation].contains(task.phase) else { return false }
        return task.terminalReason == NativeLocalWorkerRuntimeOwner.ResumableDiagnostic
            .afterAcceptance(.workspaceCallBudgetExhausted).runtimeLogMessage
    }

    /// Display only: opening this path still requires normal project approval.
    func retainedCheckoutURL(for taskID: UUID) -> URL? {
        privateParent?.root.appendingPathComponent("task-\(taskID.uuidString.lowercased())", isDirectory: true)
    }

    private func clearWorkspaceActionUsage(for taskID: UUID) {
        workspaceActionUsage[taskID] = nil
    }
    @ObservationIgnored private let applicationRootURL: URL
    @ObservationIgnored private var store: NativeLocalWorkerTaskStore?
    @ObservationIgnored private var privateParent: NativeLocalWorkerPrivateCheckoutParent?
    @ObservationIgnored private var makeRuntimeDriver: ((any ProjectRepositoryReadLease,
                                                          NativeLocalWorkerPrivateCheckoutParent,
                                                          NativeLocalWorkerTaskStore) -> any NativeLocalWorkerRuntimeDriving)?
    private var owner: ProvisioningOwner?
    private var runtimeOwner: RuntimeOwner?
    /// Reserved before minting fresh source authority. It prevents a second
    /// window from opening a private checkout while the first Start suspends.
    private var runtimeStartID: UUID?
    @ObservationIgnored private var quitHoldID: UUID?
    /// A queue load is observational only. Invalidate it when task admission
    /// begins so a late read cannot erase a newer outcome or its explanation.
    @ObservationIgnored private var refreshGeneration = UUID()

    init(rootURL: URL,
         makeRuntimeDriver injectedRuntimeDriver: ((any ProjectRepositoryReadLease,
                                                    NativeLocalWorkerPrivateCheckoutParent,
                                                    NativeLocalWorkerTaskStore) -> any NativeLocalWorkerRuntimeDriving)? = nil) {
        applicationRootURL = rootURL
        let localRoot = rootURL.appendingPathComponent("local-worker", isDirectory: true)
        let recoveredJournal = localRoot.appendingPathComponent(Self.recoveredTaskStoreName, isDirectory: true)

        // Once recovery has established a separate journal, it remains the
        // queue authority. Do not switch back merely because the retained,
        // invalid primary path was later removed or changed. The existence
        // check is only a selection hint; NativeLocalWorkerTaskStore still
        // opens the path with exact inode validation and fails closed.
        if FileManager.default.fileExists(atPath: recoveredJournal.path) {
            do {
                let taskStore = try NativeLocalWorkerTaskStore(rootURL: recoveredJournal)
                let checkoutParent = try NativeLocalWorkerPrivateCheckoutParent.open(
                    root: localRoot.appendingPathComponent("checkouts", isDirectory: true))
                store = taskStore
                privateParent = checkoutParent
                makeRuntimeDriver = injectedRuntimeDriver ?? { sourceLease, parent, store in
                    NativeLocalWorkerProductionRuntimeDriver(
                        sourceLease: sourceLease, privateParent: parent, store: store)
                }
                availability = .recovered(Self.recoveryMessage)
            } catch {
                store = nil
                privateParent = nil
                makeRuntimeDriver = nil
                availability = .unavailable("Fusion could not open protected Local Worker storage. Existing project files were not changed.")
            }
            return
        }

        do {
            let taskStore = try NativeLocalWorkerTaskStore(
                rootURL: localRoot.appendingPathComponent(Self.primaryTaskStoreName, isDirectory: true))
            let checkoutParent = try NativeLocalWorkerPrivateCheckoutParent.open(
                root: localRoot.appendingPathComponent("checkouts", isDirectory: true))
            store = taskStore
            privateParent = checkoutParent
            makeRuntimeDriver = injectedRuntimeDriver ?? { sourceLease, parent, store in
                NativeLocalWorkerProductionRuntimeDriver(
                    sourceLease: sourceLease, privateParent: parent, store: store)
            }
            availability = .ready
        } catch let error as NativeLocalWorkerTaskStore.StoreError where Self.canStartFreshJournal(after: error) {
            let primaryJournal = localRoot.appendingPathComponent(
                Self.primaryTaskStoreName, isDirectory: true
            )
            if NativeLocalWorkerTaskStore.canAuthorizeLegacyDeviceRebind(rootURL: primaryJournal) {
                // Device renumbering is recoverable only through the explicit
                // user action. Do not hide the preserved primary queue behind
                // a newly created empty tasks-v2 journal. This probe is based
                // on the immutable binding and exact reserved inodes, so it
                // also recognizes a torn or malformed recovery proof.
                store = nil
                privateParent = nil
                makeRuntimeDriver = nil
                availability = .unavailable(
                    "Fusion found preserved Local Tasks whose device identity changed. Verify them before continuing."
                )
                return
            }
            do {
                // Do not repair, rewrite, delete, or adopt a journal whose
                // inode/schema proof failed. A new fixed-name journal starts
                // with freshly captured reservations; if that name already
                // exists but is not safe, its own initializer fails closed.
                let taskStore = try NativeLocalWorkerTaskStore(rootURL: recoveredJournal)
                let checkoutParent = try NativeLocalWorkerPrivateCheckoutParent.open(
                    root: localRoot.appendingPathComponent("checkouts", isDirectory: true))
                store = taskStore
                privateParent = checkoutParent
                makeRuntimeDriver = injectedRuntimeDriver ?? { sourceLease, parent, store in
                    NativeLocalWorkerProductionRuntimeDriver(
                        sourceLease: sourceLease, privateParent: parent, store: store)
                }
                availability = .recovered(Self.recoveryMessage)
            } catch {
                store = nil
                privateParent = nil
                makeRuntimeDriver = nil
                availability = .unavailable("Fusion could not open protected Local Worker storage. Existing project files were not changed.")
            }
        } catch {
            store = nil
            privateParent = nil
            makeRuntimeDriver = nil
            availability = .unavailable("Fusion could not open protected Local Worker storage. Existing project files were not changed.")
        }
    }

    private static let recoveryMessage =
        "Fusion kept a prior Local Tasks journal separate because it failed protected-storage validation. New and recovered tasks use a fresh protected journal; existing private checkouts were not changed."

    private static func canStartFreshJournal(after error: NativeLocalWorkerTaskStore.StoreError) -> Bool {
        switch error {
        case .unsafeStorage, .corrupt, .unsupportedSchema:
            true
        case .invalidTask, .invalidTransition, .staleReceipt, .invalidCheckpoint,
             .documentTooLarge, .unavailable:
            false
        }
    }

    /// Explicitly adopts exact legacy Local Worker inodes after APFS changed
    /// their transient device number. The store performs the security checks
    /// and writes only a separate volume proof; task/checkpoint bytes remain
    /// unchanged and every later Resume still requires fresh project authority.
    func recoverLegacyDeviceIdentity() async {
        guard case .unavailable = availability, store == nil, runtimeOwner == nil,
              owner == nil, runtimeStartID == nil else { return }
        errorMessage = nil
        let localRoot = applicationRootURL.appendingPathComponent("local-worker", isDirectory: true)
        let recoveredJournal = localRoot.appendingPathComponent(Self.recoveredTaskStoreName, isDirectory: true)
        let primaryJournal = localRoot.appendingPathComponent(Self.primaryTaskStoreName, isDirectory: true)
        let target = FileManager.default.fileExists(atPath: recoveredJournal.path)
            ? recoveredJournal : primaryJournal
        do {
            try NativeLocalWorkerTaskStore.authorizeLegacyDeviceRebind(rootURL: target)
            let taskStore = try NativeLocalWorkerTaskStore(rootURL: target)
            let checkoutParent = try NativeLocalWorkerPrivateCheckoutParent.open(
                root: localRoot.appendingPathComponent("checkouts", isDirectory: true)
            )
            store = taskStore
            privateParent = checkoutParent
            makeRuntimeDriver = { sourceLease, parent, store in
                NativeLocalWorkerProductionRuntimeDriver(
                    sourceLease: sourceLease, privateParent: parent, store: store)
            }
            availability = .recovered(
                "Fusion verified the preserved Local Tasks journal on this Mac's home volume. Resume still requires fresh project access."
            )
            await refresh()
        } catch {
            errorMessage = "Fusion could not verify that this preserved journal still belongs to the same home volume. No task or project files were changed."
        }
    }

    var isProvisioning: Bool { owner != nil }
    var activeTaskID: UUID? { runtimeOwner?.taskID }
    var isStartingRuntime: Bool { runtimeStartID != nil }

    var hasActiveAgentRuns: Bool {
        owner != nil || runtimeStartID != nil ||
            (runtimeOwner != nil && diagnosticStage != "cleanup-incomplete" && diagnosticStage != "not-started")
    }

    /// Reloads durable task evidence after the runtime has proven a tool result
    /// reached its continuation. This is event-driven, not text-delta polling,
    /// and the exact active runtime identity fences late callbacks.
    private func refreshDeliveredReceipt(taskID: UUID, runtimeID: UUID) async {
        guard let store,
              runtimeOwner?.id == runtimeID,
              runtimeOwner?.taskID == taskID else { return }
        let generation = UUID()
        refreshGeneration = generation
        guard let loaded = try? await store.tasks(),
              refreshGeneration == generation,
              runtimeOwner?.id == runtimeID,
              runtimeOwner?.taskID == taskID else { return }
        tasks = loaded
    }

    func refresh(clearError: Bool = true) async {
        guard let store else { return }
        let generation = UUID()
        refreshGeneration = generation
        do {
            let loaded = try await store.tasks()
            guard refreshGeneration == generation, owner == nil else { return }
            tasks = loaded
            if clearError { errorMessage = nil }
        } catch {
            guard refreshGeneration == generation, owner == nil else { return }
            errorMessage = "Fusion could not read Local Worker tasks. Existing private checkouts were retained."
        }
    }

    /// Creates a task-private checkout and durable baseline evidence. No model,
    /// command shell, browser capability, or source-project write capability is
    /// created here.
    func provision(projects: ProjectWindowStore, paneID: UUID, modelID: String?, brief: String,
                   compactPlan: String, allowedPaths: [String], validationCommands: [String] = [],
                   approvalMode: String = "reviewed", modelRoute: NativeLocalWorkerModelRoute? = nil) async {
        guard owner == nil, runtimeOwner == nil, runtimeStartID == nil, quitHoldID == nil else { return }
        refreshGeneration = UUID()
        guard let store, let privateParent else {
            errorMessage = "Local Worker storage is unavailable."
            return
        }
        guard !brief.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !compactPlan.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            errorMessage = "Add a task brief and compact plan before preparing a worker."
            return
        }
        let normalizedPaths = Array(Set(allowedPaths.map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty })).sorted()
        guard !normalizedPaths.isEmpty else {
            errorMessage = "Add at least one allowed project path. Use . for the selected project root."
            return
        }
        let normalizedCommands = Array(Set(validationCommands.map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty })).sorted()
        // A first useful Local Worker task has one bounded check. Carrying a
        // passed check through a provider restart stays truthful only while no
        // later command can have changed the private checkout; multiple command
        // freshness needs a separate whole-worktree revision witness.
        guard normalizedCommands.count <= 1 else {
            errorMessage = "Local Worker currently supports one declared validation command per task."
            return
        }
        guard normalizedCommands.isEmpty || approvalMode == "fullAccess" else {
            errorMessage = "Declared validation commands require Full access in the private checkout."
            return
        }

        guard let modelID, NativeLiteLLMQwenFamily.matching(modelID) == .qwen38 else {
            errorMessage = "Choose a local Qwen 3.8 model before preparing a worker."
            return
        }
        do {
            let source = try await projects.makeLocalWorkerProvisioningSource(paneID: paneID)
            // Do not await between receiving the retained source lease and
            // constructing its owner. A revoked/late lease will fail closed.
            let request = NativeLocalWorkerProvisioningOperation.Request(
                modelID: modelID,
                brief: brief,
                compactPlan: compactPlan,
                allowedPaths: normalizedPaths,
                validationCommands: normalizedCommands,
                scope: .init(toolNames: ["readFile", "readFileRange", "createFile", "replaceFile", "editFile"]
                    + (normalizedCommands.isEmpty ? [] : ["runCommand"]),
                             approvalMode: approvalMode),
                modelRoute: modelRoute
            )
            let operation = NativeLocalWorkerProvisioningOperation(
                store: store, sourceLease: source.lease, privateParent: privateParent, request: request)
            let holder = ProvisioningOwner(source: source, operation: operation)
            guard source.scope.onRevocation({ [weak operation] in
                Task { await operation?.cancel() }
            }) else {
                Task { await operation.cancel() }
                throw ProjectAccessError.staleSelection
            }
            owner = holder
            diagnosticStage = "validate-request"
            errorMessage = nil

            let stageTask = Task { [weak self, weak operation] in
                while !Task.isCancelled, let operation {
                    let stage = await operation.diagnosticStage
                    await MainActor.run { [weak self] in
                        guard self?.owner === holder else { return }
                        self?.diagnosticStage = stage
                    }
                    try? await Task.sleep(for: .milliseconds(150))
                }
            }
            let outcome = await operation.result()
            stageTask.cancel()
            guard owner === holder else { return }
            owner = nil
            let terminalStage = await operation.diagnosticStage
            switch outcome {
            case .provisioned:
                diagnosticStage = "provisioned"
                await refresh()
            case .failed(let failure):
                let presentation = Self.provisioningFailurePresentation(
                    for: failure, terminalStage: terminalStage)
                diagnosticStage = presentation.diagnosticStage
                errorMessage = presentation.message
                if failure == .commitUncertain {
                    // Listing after the operation settles is read-only. It never
                    // retries task creation, deletes a private root, or claims
                    // that any loaded task belongs to this uncertain request.
                    await refresh(clearError: false)
                }
            case .cleanupIncomplete:
                let presentation = Self.provisioningFailurePresentation(
                    for: .cleanupIncomplete, terminalStage: terminalStage)
                diagnosticStage = presentation.diagnosticStage
                errorMessage = presentation.message
            }
        } catch {
            owner = nil
            diagnosticStage = "not-started"
            errorMessage = "Fusion could not obtain fresh read access for this project. Reopen the Local Worker pane from an approved project."
        }
    }

    func cancelProvisioning() {
        guard let owner else { return }
        Task { await owner.operation.cancel() }
    }

    /// Cancels a task before it owns a live runtime. No fresh project scope is
    /// minted, no model process starts, and the private checkout is retained.
    func cancelDormantTask(taskID: UUID) async {
        guard owner == nil, runtimeOwner == nil, runtimeStartID == nil, quitHoldID == nil,
              let store else { return }
        do {
            try await store.cancelDormant(taskID: taskID,
                                         reason: "Cancelled before the Local Worker run started.")
            diagnosticStage = "cancelled"
            errorMessage = nil
            await refresh(clearError: false)
        } catch {
            errorMessage = "Fusion could not cancel this Local Worker task. Its private checkout was retained."
        }
    }

    /// Starts only a persisted Full Access task, in its existing private
    /// checkout. It never upgrades a reviewed task, reuses a prior source
    /// lease, reads browser state, or builds provider credentials itself.
    func startOrResume(projects: ProjectWindowStore,
                       models: NativeModelConnectionStore,
                       paneID: UUID,
                       taskID: UUID) async {
        guard owner == nil, runtimeOwner == nil, runtimeStartID == nil,
              quitHoldID == nil else {
            errorMessage = "Another Local Worker operation is still settling."
            return
        }
        guard let store, let privateParent, let makeRuntimeDriver,
              let task = tasks.first(where: { $0.id == taskID }) else {
            errorMessage = "Fusion could not find this Local Worker task. Refresh the queue before starting it."
            return
        }
        guard task.scopeSnapshot.approvalMode == "fullAccess" else {
            errorMessage = "This task was prepared for reviewed changes. Prepare a new Full Access private-checkout task to run it as a Local Worker."
            return
        }
        guard [.ready, .interrupted, .pausedNeedsRevalidation].contains(task.phase),
              !task.requiresNativeSettlement else {
            errorMessage = "This task is not ready for a new worker attempt. Review its retained terminal evidence first."
            return
        }
        guard !task.hasUncertainDelivery else {
            errorMessage = "A prior Local Worker action has uncertain delivery. Review the retained private checkout, then cancel this task instead of resuming it."
            return
        }

        let startID = UUID()
        runtimeStartID = startID
        clearWorkspaceActionUsage(for: taskID)
        refreshGeneration = UUID()
        diagnosticStage = "minting-fresh-project-access"
        errorMessage = nil
        do {
            let source = try await projects.makeLocalWorkerRuntimeSource(paneID: paneID)
            guard runtimeStartID == startID, runtimeOwner == nil, quitHoldID == nil else {
                throw ProjectAccessError.staleSelection
            }
            let driver = makeRuntimeDriver(source.lease, privateParent, store)
            let holder = RuntimeOwner(id: startID, paneID: paneID, taskID: taskID,
                                      source: source, driver: driver)
            guard source.scope.onRevocation({ [weak self, weak holder] in
                Task { @MainActor in
                    guard let self, let holder else { return }
                    await self.cancelRuntime(holder, reason: "Project or Local Worker pane access was revoked.")
                }
            }) else {
                throw ProjectAccessError.staleSelection
            }
            runtimeOwner = holder
            let callbacks = RuntimeCallbacks(owner: self, runtimeID: startID)
            diagnosticStage = "admitting-local-qwen"
            // Fence route edits through admission; a provider rejection may
            // withdraw the pending token before the runtime's atomic claim.
            let modelReservation = try models.reserveLocalWorkerRunConfiguration(for: .litellm,
                                                                                  namedRoute: task.modelRoute,
                                                                                  modelID: task.model)
            defer { models.releaseLocalWorkerRunConfiguration(modelReservation) }
            let capturedConfiguration = modelReservation.snapshot.configuration
            try await driver.prepareAndStart(
                taskID: taskID,
                selection: source.lease.selection,
                model: modelReservation.snapshot,
                eventSink: { event in await callbacks.record(event) },
                completionSink: { completion in await callbacks.finish(completion) },
                contextRejected: {
                    do {
                        if try await models.invalidateContextProof(for: capturedConfiguration) {
                            await callbacks.contextProofChanged(retirementFailed: false)
                        }
                    } catch {
                        await callbacks.contextProofChanged(retirementFailed: true)
                    }
                }
            )
            guard runtimeOwner === holder, runtimeStartID == startID, quitHoldID == nil else {
                throw ProjectAccessError.staleSelection
            }
            diagnosticStage = "running"
            runtimeStartID = nil
            if errorMessage == "Another Local Worker operation is still settling." {
                errorMessage = nil
            }
            await refresh(clearError: false)
        } catch {
            guard runtimeStartID == startID || runtimeOwner?.id == startID else { return }
            if let holder = runtimeOwner, holder.id == startID {
                let settled = await holder.driver.cancelAndDrain(taskID: holder.taskID)
                if settled {
                    runtimeOwner = nil
                    clearWorkspaceActionUsage(for: holder.taskID)
                } else { errorMessage = "Fusion could not prove Local Worker cleanup. Its private checkout was retained for review." }
            }
            runtimeStartID = nil
            diagnosticStage = "not-started"
            if errorMessage == nil {
                if error as? NativeModelConnectionError == .notConfigured {
                    errorMessage = "This task’s model connection is unavailable. Restore it or prepare a new task."
                } else {
                    errorMessage = "Fusion could not start this Local Worker. The selected project was not changed."
                }
            }
            await refresh(clearError: false)
        }
    }

    /// Pause leaves this task resumable only after its exact runtime and
    /// private checkout drain. A later Resume must mint a new project scope.
    func pauseRuntime(taskID: UUID) {
        guard diagnosticStage != "stopping",
              let holder = runtimeOwner, holder.taskID == taskID else { return }
        Task { @MainActor in
            await pauseRuntime(holder)
        }
    }

    func stopRuntime(taskID: UUID) {
        // The first explicit intent wins. Do not let a late Cancel turn a
        // user-requested Pause into a terminal task after it began draining.
        guard diagnosticStage != "pausing",
              let holder = runtimeOwner, holder.taskID == taskID else { return }
        Task { @MainActor in
            await cancelRuntime(holder, reason: "Stopped by the user.")
        }
    }

    private func pauseRuntime(_ holder: RuntimeOwner) async {
        guard runtimeOwner === holder else { return }
        diagnosticStage = "pausing"
        appendRuntimeLog("Pausing retained Local Worker runtime.", taskID: holder.taskID)
        let settled = await holder.driver.pauseAndDrain(taskID: holder.taskID)
        // Completion may have already updated presentation through the runtime
        // callback. A stale result must not overwrite a terminal Cancel.
        guard runtimeOwner === holder, diagnosticStage == "pausing" else { return }
        if settled {
            runtimeOwner = nil
            runtimeStartID = nil
            clearWorkspaceActionUsage(for: holder.taskID)
            diagnosticStage = "paused"
            appendRuntimeLog("Paused by the user. Revalidate before resuming.", taskID: holder.taskID)
            await refresh(clearError: false)
        } else {
            diagnosticStage = "cleanup-incomplete"
            errorMessage = "Fusion could not prove Local Worker pause cleanup. Its private checkout was retained for review."
        }
    }

    private func cancelRuntime(_ holder: RuntimeOwner, reason: String) async {
        guard runtimeOwner === holder else { return }
        diagnosticStage = "stopping"
        appendRuntimeLog("Stopping retained Local Worker runtime.", taskID: holder.taskID)
        let settled = await holder.driver.cancelAndDrain(taskID: holder.taskID)
        guard runtimeOwner === holder else { return }
        if settled {
            runtimeOwner = nil
            runtimeStartID = nil
            clearWorkspaceActionUsage(for: holder.taskID)
            diagnosticStage = "cancelled"
            appendRuntimeLog(reason, taskID: holder.taskID)
            await refresh(clearError: false)
        } else {
            diagnosticStage = "cleanup-incomplete"
            errorMessage = "Fusion could not prove Local Worker cleanup. Its private checkout was retained for review."
        }
    }

    private func runtimeFinished(_ holder: RuntimeOwner,
                                 completion: NativeLocalWorkerRuntimeOwner.Completion) async {
        guard runtimeOwner === holder else { return }
        switch completion {
        case .settled:
            runtimeOwner = nil
            runtimeStartID = nil
            clearWorkspaceActionUsage(for: holder.taskID)
            diagnosticStage = "settled"
            appendRuntimeLog("Native Local Worker settlement completed.", taskID: holder.taskID)
            await refresh(clearError: false)
        case .paused:
            runtimeOwner = nil
            runtimeStartID = nil
            clearWorkspaceActionUsage(for: holder.taskID)
            diagnosticStage = "paused"
            appendRuntimeLog("Paused by the user. Revalidate before resuming.", taskID: holder.taskID)
            await refresh(clearError: false)
        case .resumable(let diagnostic):
            runtimeOwner = nil
            runtimeStartID = nil
            clearWorkspaceActionUsage(for: holder.taskID)
            diagnosticStage = "paused"
            appendRuntimeLog(diagnostic.runtimeLogMessage, taskID: holder.taskID)
            appendRuntimeLog(diagnostic.recoveryLogMessage, taskID: holder.taskID)
            await refresh(clearError: false)
        case .quarantined:
            diagnosticStage = "cleanup-incomplete"
            errorMessage = "Fusion retained this Local Worker checkout because native cleanup or final evidence is incomplete."
            appendRuntimeLog("Native Local Worker requires retained-evidence review.", taskID: holder.taskID)
            await refresh(clearError: false)
        }
    }

    private func appendRuntimeLog(_ value: String, taskID: UUID) {
        var entries = runtimeLog[taskID] ?? []
        entries.append(value)
        runtimeLog[taskID] = Array(entries.suffix(24))
    }

    private static func runtimeEventLabel(_ event: NativeRuntimeEvent) -> String {
        switch event {
        case .accepted: return "Local runtime accepted the prepared task."
        case .waitingForConnection: return "Waiting for the model connection."
        case .answeringModel: return "Local runtime identified the answering model."
        case .delta, .reasoningDelta: return "Local runtime produced response progress."
        case .contextProgress: return "Local runtime updated context accounting."
        case .requestWitness: return "Local runtime reported request verification."
        case .contextSettled: return "Local runtime settled context accounting."
        case .toolActivity(let toolName, _): return "Local runtime requested \(toolName)."
        case .workspaceToolActivity(let toolName, _, let usedCalls, _):
            return "Local runtime requested \(toolName) (action \(usedCalls) of \(NativeWorkspaceToolLimits.maximumCalls))."
        case .toolReceiptDelivered: return "Local Worker recorded verified tool evidence."
        case .completed: return "Local runtime produced a terminal response; native evidence is settling."
        case .fileProposal: return "Local runtime returned an unsupported file proposal."
        }
    }

    /// Freeze new worker admission before the app begins its asynchronous quit
    /// drain. An action already minting fresh source authority is allowed to
    /// return so it can observe this hold and clean up; quit then joins it.
    func prepareForQuit(_ id: UUID) -> Bool {
        guard quitHoldID == nil else { return false }
        quitHoldID = id
        return true
    }

    func cancelQuit(_ id: UUID) {
        guard quitHoldID == id else { return }
        quitHoldID = nil
    }

    func drainForQuit(_ id: UUID) async -> Bool {
        guard quitHoldID == id else { return false }
        // `startOrResume` checks the hold after its authority-minting await and
        // tears down its exact source/runtime before clearing this marker. Do
        // not race it by accepting Quit while a fresh source can still escape.
        while runtimeStartID != nil {
            try? await Task.sleep(for: .milliseconds(50))
            guard quitHoldID == id else { return false }
        }
        if let runtimeOwner {
            let settled = await runtimeOwner.driver.cancelAndDrain(taskID: runtimeOwner.taskID)
            guard settled else {
                diagnosticStage = "cleanup-incomplete"
                errorMessage = "Fusion could not yet settle Local Worker runtime cleanup. The private checkout was retained."
                return false
            }
            guard self.runtimeOwner === runtimeOwner else { return false }
            self.runtimeOwner = nil
        }
        if let owner {
            let settled = await owner.operation.drain()
            guard settled else {
                errorMessage = "Fusion could not yet settle Local Worker cleanup. The private artifact was retained."
                return false
            }
        }
        guard quitHoldID == id else { return false }
        return true
    }
}
