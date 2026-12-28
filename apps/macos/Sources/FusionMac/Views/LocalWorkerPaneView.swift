import SwiftUI

/// Project-scoped local coding tasks. A task always uses a private checkout;
/// the selected project and browser authority remain outside this surface.
struct LocalWorkerPaneView: View {
    @Environment(\.workspacePaneRole) private var paneRole: WorkspacePaneRole
    let workspace: WorkspaceStore
    let paneID: UUID
    let coordinator: NativeLocalWorkerTaskCoordinator?
    let historyOnly: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(NativeModelConnectionStore.self) private var modelConnections: NativeModelConnectionStore?
    @State private var taskPrompt = ""
    @State private var allowedPaths = "."
    @State private var validationCommands = ""
    @State private var approvalMode = "fullAccess"
    @State private var isCreatingTask = false
    @State private var expandedTaskID: UUID?
    @State private var evidenceTaskID: UUID?
    @State private var showTaskHistory = true
    @State private var showTaskDetails = false
    @State private var showValidationCommand = false
    @State private var workerChoiceID: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                if let coordinator {
                    switch coordinator.availability {
                    case .unavailable(let detail): unavailable(detail, coordinator: coordinator)
                    case .ready:
                        if !historyOnly && isCreatingTask { taskForm(coordinator) }
                        queue(coordinator)
                    case .recovered(let detail):
                        recovery(detail)
                        if !historyOnly && isCreatingTask { taskForm(coordinator) }
                        queue(coordinator)
                    }
                } else {
                    starting
                }
            }
            .frame(maxWidth: 760, alignment: .leading)
            .padding(24)
        }
        .task(id: coordinator != nil) { await coordinator?.refresh() }
        .task(id: workspace.pendingLocalWorkerDraftLaunch?.id) {
            guard !historyOnly else { return }
            guard let launch = workspace.consumeLocalWorkerDraftLaunch(for: paneID) else { return }
            openNewTaskForm()
            taskPrompt = launch.brief
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(paneRole.background)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(historyOnly ? "Previous coding tasks" : "Local Tasks")
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "cpu")
                .font(.title2)
                .foregroundStyle(Spectrum.info)
                .frame(width: 30, height: 30)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(historyOnly ? "Previous coding tasks" : "Local Tasks")
                    .font(.title2.weight(.semibold))
                Text(historyOnly ? "Earlier standalone tasks and their private checkout evidence appear here."
                    : "Independent Qwen tasks appear here. Use Chat for regular coding.")
                    .font(.subheadline)
                    .foregroundStyle(Spectrum.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    authorityBadge("Qwen · local", systemImage: "cpu")
                    authorityBadge("Private checkout", systemImage: "shippingbox")
                }
                .padding(.top, 2)
                if let qwenWorkerBudget {
                    NativeQwenWorkerBudgetLabel(budget: qwenWorkerBudget)
                }
            }
            if historyOnly {
                Spacer()
                Button("Done") { dismiss() }
                    .accessibilityIdentifier("localWorker.closeHistory")
            }
        }
    }

    /// Presentation reads the current, already-measured budget. It does not
    /// start a probe or receive provider credentials.
    private var qwenWorkerBudget: NativeQwenContextNegotiation.WorkerBudget? {
        try? modelConnections?.qwenWorkerBudget(namedRoute: namedWorkerChoice?.route, modelID: namedWorkerChoice?.modelID)
    }

    private func authorityBadge(_ title: String, systemImage: String) -> some View {
        Label(title, systemImage: systemImage)
            .font(.caption.weight(.medium))
            .foregroundStyle(Spectrum.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(Spectrum.raised, in: Capsule())
    }

    private func queue(_ coordinator: NativeLocalWorkerTaskCoordinator) -> some View {
        let tasks = presentedTasks(coordinator)
        let activeTasks = tasks.filter {
            taskPresentationGroup($0, activeTaskID: coordinator.activeTaskID) < 2
        }
        let previousTasks = tasks.filter {
            taskPresentationGroup($0, activeTaskID: coordinator.activeTaskID) == 2
        }

        return card {
            HStack(spacing: 12) {
                Label(historyOnly ? "Task history" : "Task queue", systemImage: "checklist")
                    .font(.headline)
                Spacer()
                if !historyOnly {
                    Button(isCreatingTask ? "Cancel" : "New Task", systemImage: isCreatingTask ? "xmark" : "plus") {
                        isCreatingTask ? resetTaskForm() : openNewTaskForm()
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("localWorker.newTask")
                }
            }

            if coordinator.tasks.isEmpty {
                ContentUnavailableView {
                    Label("No local tasks yet", systemImage: "checklist")
                } description: {
                    Text(historyOnly ? "No previous coding tasks were found."
                        : "Prepare a task to create an isolated checkout for Qwen.")
                } actions: {
                    if !historyOnly && !isCreatingTask {
                        Button("New Task", systemImage: "plus") { openNewTaskForm() }
                    }
                }
                .accessibilityIdentifier("localWorker.emptyQueue")
            } else {
                if !activeTasks.isEmpty {
                    Text("Current tasks")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Spectrum.body)
                    ForEach(activeTasks, id: \.id) { task in
                        taskRow(task, coordinator: coordinator)
                        if task.id != activeTasks.last?.id { Divider() }
                    }
                }
                if !previousTasks.isEmpty {
                    DisclosureGroup(isExpanded: $showTaskHistory) {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(previousTasks, id: \.id) { task in
                                taskRow(task, coordinator: coordinator)
                                if task.id != previousTasks.last?.id { Divider() }
                            }
                        }
                        .padding(.top, 6)
                    } label: {
                        Text("Previous tasks (\(previousTasks.count))")
                            .font(.subheadline.weight(.medium))
                    }
                    .padding(.top, activeTasks.isEmpty ? 0 : 4)
                }
                if !historyOnly && activeTasks.isEmpty && !previousTasks.isEmpty {
                    Text("No current tasks. Start a new one when you want Qwen to work independently.")
                        .font(.caption)
                        .foregroundStyle(Spectrum.secondary)
                }
            }
            if let error = coordinator.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(Spectrum.warning)
                    .accessibilityIdentifier("localWorker.error")
            }
        }
        .accessibilityIdentifier("localWorker.queue")
    }

    private func taskRow(_ task: NativeLocalWorkerTaskStore.Task,
                         coordinator: NativeLocalWorkerTaskCoordinator) -> some View {
        let title = statusTitle(for: task, coordinator: coordinator)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                Button {
                    expandedTaskID = expandedTaskID == task.id ? nil : task.id
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        // A collapsed row is one scannable line: brief, status,
                        // and its action. The project name moves into the
                        // expanded details rather than taking a second line.
                        Text(task.brief)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(expandedTaskID == task.id ? 3 : 1)
                        Spacer(minLength: 8)
                        Text(title)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(statusColor(for: task, coordinator: coordinator))
                        Image(systemName: expandedTaskID == task.id ? "chevron.up" : "chevron.down")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Spectrum.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: "\(task.brief), \(title)"))
                .accessibilityHint(expandedTaskID == task.id ? "Hide task details" : "Show task details")

                rowControls(task, coordinator: coordinator)
            }

            if expandedTaskID == task.id {
                taskDetail(task, coordinator: coordinator)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder private func rowControls(_ task: NativeLocalWorkerTaskStore.Task,
                                          coordinator: NativeLocalWorkerTaskCoordinator) -> some View {
        if historyOnly && coordinator.activeTaskID != task.id {
            EmptyView()
        } else if task.requiresNativeSettlement && task.phase != .finalizing {
            EmptyView()
        } else if coordinator.activeTaskID == task.id {
            HStack(spacing: 6) {
                Button("Pause", systemImage: "pause.fill") { coordinator.pauseRuntime(taskID: task.id) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(task.phase == .cancelling || coordinator.diagnosticStage == "stopping" || coordinator.diagnosticStage == "pausing")
                    .accessibilityLabel("Pause running task: \(task.brief)")
                    .accessibilityIdentifier("localWorker.pause.\(task.id.uuidString)")
                    .help("Pause this task. Resume requires fresh project authorization.")
                Button("Cancel", role: .destructive) { coordinator.stopRuntime(taskID: task.id) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                        .disabled(
                            task.phase == .cancelling ||
                            coordinator.diagnosticStage == "pausing" ||
                            coordinator.diagnosticStage == "stopping"
                        )
                    .accessibilityLabel("Cancel running task: \(task.brief)")
                    .accessibilityIdentifier("localWorker.stop.\(task.id.uuidString)")
            }
        } else if NativeLocalWorkerTaskPresentation.shouldOfferUncertainDeliveryCancellation(
            hasUncertainDelivery: task.hasUncertainDelivery, phase: task.phase
        ) {
            Button("Cancel", role: .destructive) {
                Task { await coordinator.cancelDormantTask(taskID: task.id) }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(coordinator.activeTaskID != nil || coordinator.isStartingRuntime || coordinator.isProvisioning)
            .accessibilityLabel("Cancel task requiring delivery review: \(task.brief)")
            .help("Review the private checkout before cancelling this task. It cannot safely resume.")
        } else if [.ready, .interrupted, .pausedNeedsRevalidation].contains(task.phase) {
            HStack(spacing: 6) {
                if task.scopeSnapshot.approvalMode == "fullAccess" {
                    Button(task.phase == .ready ? "Start" : "Resume", systemImage: "play.fill") {
                        guard let projects = workspace.projects, let modelConnections else { return }
                        Task {
                            await coordinator.startOrResume(projects: projects, models: modelConnections,
                                                            paneID: paneID, taskID: task.id)
                        }
                    }
                    .buttonStyle(.fusionProminent)
                    .controlSize(.small)
                    .disabled(coordinator.activeTaskID != nil || coordinator.isStartingRuntime || workspace.projects?.selection == nil)
                    .accessibilityIdentifier("localWorker.start.\(task.id.uuidString)")
                }
                Button("Cancel", role: .destructive) {
                    Task { await coordinator.cancelDormantTask(taskID: task.id) }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(coordinator.activeTaskID != nil || coordinator.isStartingRuntime || coordinator.isProvisioning)
                .accessibilityLabel("Cancel prepared task: \(task.brief)")
                .accessibilityIdentifier("localWorker.cancel.\(task.id.uuidString)")
                .help("Cancel this task before it runs. Its private checkout is retained for review.")
            }
        }
    }

    @ViewBuilder private func taskDetail(_ task: NativeLocalWorkerTaskStore.Task,
                                         coordinator: NativeLocalWorkerTaskCoordinator) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            taskDetail("Project", task.project.displayName)
            if historyOnly, let checkout = coordinator.retainedCheckoutURL(for: task.id) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Retained private checkout (if present)")
                        .font(.caption.weight(.semibold)).foregroundStyle(Spectrum.body)
                    Text(checkout.path)
                        .font(.caption.monospaced()).foregroundStyle(Spectrum.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("To continue through Chat, open this folder as a project and grant Chat access there. Viewing this history grants no access.")
                        .font(.caption).foregroundStyle(Spectrum.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            taskDetail("Files Qwen can access", task.allowedPaths.joined(separator: ", "))
            taskDetail("Change access", changeAccessLabel(task.scopeSnapshot.approvalMode))
            if !task.validationCommands.isEmpty {
                taskDetail("Validation", "One declared command")
            }
            if task.hasUncertainDelivery {
                Label("A prior action has uncertain delivery. Review the retained private checkout; this task cannot safely resume.", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(Spectrum.warning)
            }

            taskActionContext(task, coordinator: coordinator)
            result(task)

            DisclosureGroup("Activity & Evidence", isExpanded: evidenceBinding(for: task.id)) {
                VStack(alignment: .leading, spacing: 10) {
                    taskDetail("Plan", task.compactPlan)
                    taskDetail("Private branch", task.worktree.branch)
                    receipts(task)
                    resumeEvidence(task)
                    evidence(task)
                    runtimeLog(task, coordinator: coordinator)
                }
                .padding(.top, 4)
            }
            .font(.subheadline)
        }
        .padding(.leading, 2)
        .accessibilityIdentifier("localWorker.details.\(task.id.uuidString)")
    }

    private var workerModelID: String? {
        if modelConnections?.named != nil { return namedWorkerChoice?.modelID }
        guard let modelID = modelConnections?.connections.first(where: { $0.kind == .litellm })?.modelID,
              NativeLiteLLMQwenFamily.matching(modelID) == .qwen38 else { return nil }
        return modelID
    }

    private var selectedWorkerChoiceID: String { workerChoiceID ?? modelConnections?.importedWorkerChoice?.id ?? "" }
    private var namedWorkerChoice: NativeLocalWorkerModelChoice? {
        modelConnections?.namedWorkerChoices.first { $0.id == selectedWorkerChoiceID }
    }

    private func taskForm(_ coordinator: NativeLocalWorkerTaskCoordinator) -> some View {
        card {
            HStack {
                Label("New local task", systemImage: "plus.rectangle.on.rectangle")
                    .font(.headline)
                Spacer()
                Text(workerModelID ?? "Qwen 3.8 required")
                    .font(.caption.monospaced())
                    .foregroundStyle(Spectrum.info)
            }
            if let modelConnections, modelConnections.named != nil {
                Picker("Model connection", selection: Binding(get: { selectedWorkerChoiceID }, set: { workerChoiceID = $0 })) {
                    Text("Choose a local Qwen 3.8 model").tag("")
                    ForEach(modelConnections.namedWorkerChoices) { choice in
                        Text("\(choice.connectionName) · \(choice.modelName)").tag(choice.id)
                    }
                }
                .accessibilityIdentifier("localWorker.modelConnection")
            }
            // The prompt is the only thing most tasks need, so it comes first
            // and carries a single short sentence about where the work happens.
            VStack(alignment: .leading, spacing: 6) {
                Text("Task prompt")
                    .font(.subheadline.weight(.medium))
                TextField("Describe what Qwen should do…", text: $taskPrompt, axis: .vertical)
                    .lineLimit(3...12)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("localWorker.brief")
                    .accessibilityLabel("Task instructions for local worker")
                    .accessibilityHint("Enter instructions for local Qwen execution. The field grows as you write.")
                Text("Runs in a private checkout. Your open project is not changed.")
                    .font(.caption)
                    .foregroundStyle(Spectrum.secondary)
            }

            DisclosureGroup("Access & validation", isExpanded: $showTaskDetails) {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Files Qwen can access")
                            .font(.subheadline.weight(.medium))
                        TextEditor(text: $allowedPaths)
                            .font(.body.monospaced())
                            .frame(minHeight: 48, maxHeight: 100)
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Spectrum.edge.opacity(0.55)))
                            .accessibilityIdentifier("localWorker.allowedPaths")
                        Text("Use . for the approved project root, or one relative path per line.")
                            .font(.caption).foregroundStyle(Spectrum.secondary)
                    }
                    Picker("Change access", selection: $approvalMode) {
                        Text("Prepare only").tag("reviewed")
                        Text("Allow edits in private checkout").tag("fullAccess")
                    }
                    .pickerStyle(.menu)
                    Text(changeAccessHelp)
                        .font(.caption).foregroundStyle(Spectrum.secondary)

                    if approvalMode == "fullAccess" {
                        DisclosureGroup("Validation command (optional)", isExpanded: $showValidationCommand) {
                            VStack(alignment: .leading, spacing: 5) {
                                TextEditor(text: $validationCommands)
                                    .font(.body.monospaced())
                                    .frame(minHeight: 48, maxHeight: 100)
                                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Spectrum.edge.opacity(0.55)))
                                    .accessibilityIdentifier("localWorker.validationCommands")
                                Text("One declared command, 10-minute limit.")
                                    .font(.caption).foregroundStyle(Spectrum.secondary)
                            }
                            .padding(.top, 4)
                        }
                    }
                }
                .padding(.top, 4)
            }

            HStack(spacing: 10) {
                Button("Prepare Task", systemImage: "shippingbox") {
                    guard let projects = workspace.projects, let workerModelID else { return }
                    let workerRoute = namedWorkerChoice?.route
                    let existingIDs = Set(coordinator.tasks.map(\.id))
                    let paths = allowedPaths.split(whereSeparator: \.isNewline).map(String.init)
                    let commands = approvalMode == "fullAccess"
                        ? validationCommands.split(whereSeparator: \.isNewline).map(String.init)
                        : []
                    Task {
                        await coordinator.provision(projects: projects, paneID: paneID, modelID: workerModelID,
                                                    brief: NativeLocalWorkerTaskPresentation.taskRowBrief(from: taskPrompt), compactPlan: taskPrompt,
                                                    allowedPaths: paths, validationCommands: commands,
                                                    approvalMode: approvalMode, modelRoute: workerRoute)
                        if let created = coordinator.tasks.first(where: { !existingIDs.contains($0.id) }) {
                            expandedTaskID = created.id
                            isCreatingTask = false
                        }
                    }
                }
                .disabled(workerModelID == nil || !canPrepareTask || coordinator.isProvisioning)
                .accessibilityIdentifier("localWorker.prepare")
                Button("Cancel", role: .cancel) { resetTaskForm() }
                    .disabled(coordinator.isProvisioning)
                    .accessibilityIdentifier("localWorker.cancelDraft")
                if coordinator.isProvisioning {
                    ProgressView().controlSize(.small)
                    Text("Preparing private checkout…")
                        .font(.caption).foregroundStyle(Spectrum.secondary)
                    Button("Cancel preparation", role: .cancel) { coordinator.cancelProvisioning() }
                }
            }
            if workspace.projects?.selection == nil {
                Text("Open an approved Git project before preparing a local task.")
                    .font(.caption).foregroundStyle(Spectrum.warning)
            }
            if let error = coordinator.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(Spectrum.warning)
                    .accessibilityIdentifier("localWorker.error")
            }
        }
    }

    private var canPrepareTask: Bool {
        workspace.projects?.selection != nil &&
        !taskPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !allowedPaths.split(whereSeparator: \.isNewline).isEmpty
    }

    /// States only what the two modes actually differ on. The private-checkout
    /// guarantee is already stated once, under the task prompt.
    private var changeAccessHelp: String {
        approvalMode == "fullAccess"
            ? "Qwen can edit files while it works."
            : "Prepares the task without running Qwen."
    }

    @ViewBuilder private func taskActionContext(_ task: NativeLocalWorkerTaskStore.Task,
                                                coordinator: NativeLocalWorkerTaskCoordinator) -> some View {
        if task.requiresNativeSettlement && task.phase != .finalizing {
            VStack(alignment: .leading, spacing: 3) {
                Label("Needs manual review", systemImage: "lock.trianglebadge.exclamationmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Spectrum.warning)
                Text("Fusion kept this private checkout because cleanup could not be confirmed. This task cannot resume yet.")
                    .font(.caption)
                    .foregroundStyle(Spectrum.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityIdentifier("localWorker.quarantine.\(task.id.uuidString)")
        } else if coordinator.activeTaskID == task.id {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                if task.phase == .cancelling || coordinator.diagnosticStage == "stopping" {
                    Text("Cancelling…")
                        .font(.caption).foregroundStyle(Spectrum.info)
                } else if coordinator.diagnosticStage == "pausing" {
                    Text("Pausing…")
                        .font(.caption).foregroundStyle(Spectrum.info)
                } else if let usage = coordinator.workspaceActionUsage[task.id] {
                    Text("Working · \(usage.usedCalls) used · \(usage.remainingCalls) remaining")
                        .font(.caption)
                        .foregroundStyle(usage.remainingCalls <= 2 ? Spectrum.warning : Spectrum.info)
                } else {
                    Text("Working…")
                        .font(.caption).foregroundStyle(Spectrum.info)
                }
            }
        } else if historyOnly {
            Text("This task remains available for review. Continue in Chat using its private checkout when appropriate.")
                .font(.caption).foregroundStyle(Spectrum.secondary)
        } else if task.scopeSnapshot.approvalMode != "fullAccess" {
            Text("Prepared for review only. Qwen will not run for this task.")
                .font(.caption).foregroundStyle(Spectrum.warning)
        } else if coordinator.callBudgetWasExhausted(for: task) {
            Text("Call limit reached. Review recorded activity, then resume with fresh project authorization.")
                .font(.caption).foregroundStyle(Spectrum.warning)
        } else if [.ready, .interrupted, .pausedNeedsRevalidation].contains(task.phase) {
            Text("Use Start or Resume from the task row. Qwen receives fresh project access only in this private checkout.")
                .font(.caption).foregroundStyle(Spectrum.secondary)
        } else if task.completedFromTaskHistory {
            Text("Completed from verified task history without replaying project tools.")
                .font(.caption).foregroundStyle(Spectrum.secondary)
        } else {
            Text("This task needs review before it can run again.")
                .font(.caption).foregroundStyle(Spectrum.warning)
        }
    }

    @ViewBuilder private func result(_ task: NativeLocalWorkerTaskStore.Task) -> some View {
        let hasResult = task.handoff != .empty || task.terminalEvidence != nil || !task.terminalReason.isEmpty
        if hasResult {
            VStack(alignment: .leading, spacing: 5) {
                Text("Result").font(.caption.weight(.semibold)).foregroundStyle(Spectrum.body)
                if !task.handoff.changedFiles.isEmpty {
                    Text("Changed: \(task.handoff.changedFiles.map(\.path).joined(separator: ", "))")
                        .font(.caption).foregroundStyle(Spectrum.secondary)
                }
                if !task.handoff.commandResults.isEmpty {
                    let passed = task.handoff.commandResults.allSatisfy(\.passed)
                    Label(passed ? "Validation passed" : "Validation needs attention",
                          systemImage: passed ? "checkmark.circle" : "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(passed ? Spectrum.info : Spectrum.warning)
                }
                if let terminalEvidence = task.terminalEvidence {
                    Text("Git evidence captured at \(String(terminalEvidence.git.head.prefix(12))).")
                        .font(.caption.monospaced()).foregroundStyle(Spectrum.secondary)
                }
                if !task.handoff.unresolved.isEmpty && !task.completedFromTaskHistory {
                    Text(task.handoff.unresolved.joined(separator: "\n"))
                        .font(.caption).foregroundStyle(Spectrum.warning)
                }
                if !task.terminalReason.isEmpty && !task.completedFromTaskHistory {
                    Text(task.terminalReason)
                        .font(.caption).foregroundStyle(Spectrum.secondary)
                }
            }
        }
    }

    @ViewBuilder private func runtimeLog(_ task: NativeLocalWorkerTaskStore.Task,
                                         coordinator: NativeLocalWorkerTaskCoordinator) -> some View {
        let entries = coordinator.runtimeLog[task.id] ?? []
        if !entries.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                Text("Activity").font(.caption.weight(.semibold)).foregroundStyle(Spectrum.body)
                ForEach(Array(entries.enumerated()), id: \.offset) { item in
                    Text(item.element).font(.caption).foregroundStyle(Spectrum.secondary)
                }
            }
            .accessibilityIdentifier("localWorker.log.\(task.id.uuidString)")
        }
    }

    private func taskDetail(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(Spectrum.body)
            Text(value).font(.caption).foregroundStyle(Spectrum.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private func receipts(_ task: NativeLocalWorkerTaskStore.Task) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Tool activity").font(.caption.weight(.semibold)).foregroundStyle(Spectrum.body)
            if task.receipts.isEmpty {
                Text("No tool activity is recorded yet.")
                    .font(.caption).foregroundStyle(Spectrum.secondary)
            } else {
                ForEach(Array(task.receipts.enumerated()), id: \.offset) { item in
                    let receipt = item.element
                    Text("#\(receipt.sequence) · \(receipt.toolName) · \(receiptResult(receipt)) · \(deliveryLabel(receipt.delivery))")
                        .font(.caption.monospaced()).foregroundStyle(Spectrum.secondary)
                }
            }
        }
        .accessibilityIdentifier("localWorker.receipts.\(task.id.uuidString)")
    }

    @ViewBuilder private func evidence(_ task: NativeLocalWorkerTaskStore.Task) -> some View {
        let fileReceipts = task.receipts.filter { $0.kind == .mutation }
        let commandReceipts = task.receipts.filter { $0.kind == .command }
        Group {
            if !fileReceipts.isEmpty || !commandReceipts.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                Text("Receipt details").font(.caption.weight(.semibold)).foregroundStyle(Spectrum.body)
                ForEach(Array(fileReceipts.enumerated()), id: \.offset) { item in
                    let receipt = item.element
                    Text("Changed file #\(receipt.sequence): \(receipt.path) · \(receipt.byteCount) bytes · \(shortDigest(receipt.sha256))")
                        .font(.caption.monospaced()).foregroundStyle(Spectrum.secondary)
                }
                ForEach(Array(commandReceipts.enumerated()), id: \.offset) { item in
                    let receipt = item.element
                    Text("Command #\(receipt.sequence): \(commandResult(receipt.command))")
                        .font(.caption.monospaced()).foregroundStyle(Spectrum.secondary)
                    if let output = receipt.command.outputExcerpt {
                        taskDetail("Bounded command output", output)
                    }
                }
                }
            }
        }
        .accessibilityIdentifier("localWorker.evidence.\(task.id.uuidString)")
    }

    @ViewBuilder private func resumeEvidence(_ task: NativeLocalWorkerTaskStore.Task) -> some View {
        if let checkpoint = task.resumeCheckpoint {
            VStack(alignment: .leading, spacing: 3) {
                Text("Resume checkpoint").font(.caption.weight(.semibold)).foregroundStyle(Spectrum.body)
                Text("Receipt count: \(checkpoint.deliveredReceiptSequence) · \(checkpoint.stage)")
                    .font(.caption.monospaced())
                    .foregroundStyle(Spectrum.secondary)
                taskDetail("Summary", checkpoint.untrustedSummary)
            }
            .accessibilityIdentifier("localWorker.resumeEvidence.\(task.id.uuidString)")
        }
    }

    private func statusTitle(for task: NativeLocalWorkerTaskStore.Task,
                             coordinator: NativeLocalWorkerTaskCoordinator) -> String {
        // `requiresNativeSettlement` is set while a valid finalization drains,
        // so only surface review language after that active boundary ends.
        if task.requiresNativeSettlement && task.phase != .finalizing {
            return "Needs review"
        }
        if coordinator.activeTaskID == task.id,
           let usage = coordinator.workspaceActionUsage[task.id] {
            return "\(usage.usedCalls) used · \(usage.remainingCalls) remaining"
        }
        if coordinator.callBudgetWasExhausted(for: task) {
            return "Call limit reached"
        }
        if NativeLocalWorkerTaskPresentation.shouldOfferUncertainDeliveryCancellation(
            hasUncertainDelivery: task.hasUncertainDelivery, phase: task.phase
        ) {
            return "Review required"
        }
        if task.completedFromTaskHistory { return "Completed" }
        switch task.phase {
        case .ready: return "Ready"
        case .running: return "Running"
        case .finalizing: return "Finishing"
        case .cancelling: return "Stopping"
        case .cancelled: return "Stopped"
        case .completed: return "Completed"
        case .failed: return "Needs attention"
        case .interrupted: return "Interrupted"
        case .pausedNeedsRevalidation: return "Ready to resume"
        }
    }

    private func statusColor(for task: NativeLocalWorkerTaskStore.Task,
                             coordinator: NativeLocalWorkerTaskCoordinator) -> Color {
        if coordinator.callBudgetWasExhausted(for: task) { return Spectrum.warning }
        if coordinator.activeTaskID == task.id,
           let usage = coordinator.workspaceActionUsage[task.id], usage.remainingCalls <= 2 {
            return Spectrum.warning
        }
        if task.completedFromTaskHistory { return Spectrum.secondary }
        return NativeLocalWorkerTaskPresentation.shouldOfferUncertainDeliveryCancellation(
            hasUncertainDelivery: task.hasUncertainDelivery, phase: task.phase
        ) ? Spectrum.warning :
        task.phase == .finalizing ? Spectrum.info :
            task.requiresNativeSettlement || task.phase == .failed ? Spectrum.warning :
            task.phase == .ready || task.phase == .running ? Spectrum.info : Spectrum.secondary
    }

    private func changeAccessLabel(_ mode: String) -> String {
        mode == "fullAccess" ? "Edits allowed in private checkout" : "Prepare only"
    }

    private func evidenceBinding(for taskID: UUID) -> Binding<Bool> {
        Binding(get: { evidenceTaskID == taskID }, set: { expanded in
            evidenceTaskID = expanded ? taskID : nil
        })
    }

    private func receiptResult(_ receipt: NativeLocalWorkerTaskStore.Receipt) -> String {
        switch receipt.kind {
        case .read: "read \(receipt.path)"
        case .mutation: "changed \(receipt.path)"
        case .command: commandResult(receipt.command)
        case .noMutation: receipt.detail
        }
    }

    private func commandResult(_ outcome: NativeLocalWorkerTaskStore.CommandOutcome) -> String {
        outcome.status == "notLaunched" ? "not launched" : "\(outcome.status), exit \(outcome.exitCode)"
    }

    private func deliveryLabel(_ delivery: NativeLocalWorkerTaskStore.Delivery) -> String {
        switch delivery {
        case .pending: "awaiting confirmation"
        case .delivered: "delivered"
        case .notDeliveredAfterRevocation: "not delivered after revocation"
        case .deliveryUncertain: "delivery uncertain"
        }
    }

    private func shortDigest(_ digest: String) -> String { String(digest.prefix(12)) }

    private func unavailable(_ detail: String, coordinator: NativeLocalWorkerTaskCoordinator) -> some View {
        card {
            Label("Local Tasks unavailable", systemImage: "exclamationmark.triangle")
                .foregroundStyle(Spectrum.warning)
            Text(detail).foregroundStyle(Spectrum.body)
            Text("If this followed a macOS restart or volume remount, Fusion can verify the exact preserved inodes against your home volume. This does not start a model or change project files.")
                .font(.caption)
                .foregroundStyle(Spectrum.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let message = coordinator.errorMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(Spectrum.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button("Verify Preserved Tasks") {
                Task { await coordinator.recoverLegacyDeviceIdentity() }
            }
            .buttonStyle(.fusionProminent)
            .accessibilityIdentifier("localWorker.verifyPreservedTasks")
        }
    }

    private func recovery(_ detail: String) -> some View {
        card {
            Label("Previous Local Tasks preserved", systemImage: "lock.shield")
                .foregroundStyle(Spectrum.warning)
            Text(detail).foregroundStyle(Spectrum.body)
        }
    }

    private var starting: some View {
        card {
            Label("Local Tasks are starting", systemImage: "lock.shield")
                .font(.headline).foregroundStyle(Spectrum.secondary)
            Text("Fusion has not finished opening its local task storage yet.")
                .font(.subheadline).foregroundStyle(Spectrum.secondary)
        }
    }

    private func card<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12, content: content)
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Spectrum.surface, in: RoundedRectangle(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).stroke(Spectrum.edge.opacity(0.35), lineWidth: 1) }
    }

    private func openNewTaskForm() {
        taskPrompt = ""
        allowedPaths = "."
        validationCommands = ""
        approvalMode = "fullAccess"
        isCreatingTask = true
        showTaskDetails = false
        showValidationCommand = false
    }

    private func resetTaskForm() {
        taskPrompt = ""
        allowedPaths = "."
        validationCommands = ""
        approvalMode = "fullAccess"
        showTaskDetails = false
        showValidationCommand = false
        isCreatingTask = false
    }

    private func presentedTasks(_ coordinator: NativeLocalWorkerTaskCoordinator) -> [NativeLocalWorkerTaskStore.Task] {
        coordinator.tasks.sorted { lhs, rhs in
            let leftGroup = taskPresentationGroup(lhs, activeTaskID: coordinator.activeTaskID)
            let rightGroup = taskPresentationGroup(rhs, activeTaskID: coordinator.activeTaskID)
            if leftGroup != rightGroup { return leftGroup < rightGroup }
            if lhs.createdAtMilliseconds != rhs.createdAtMilliseconds {
                return lhs.createdAtMilliseconds > rhs.createdAtMilliseconds
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    private func taskPresentationGroup(_ task: NativeLocalWorkerTaskStore.Task,
                                       activeTaskID: UUID?) -> Int {
        if task.id == activeTaskID || task.phase.isActive { return 0 }
        if task.requiresNativeSettlement || [.ready, .interrupted, .pausedNeedsRevalidation].contains(task.phase) {
            return 1
        }
        return 2
    }
}
