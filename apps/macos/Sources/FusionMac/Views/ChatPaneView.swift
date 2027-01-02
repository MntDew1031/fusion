import AppKit
import Observation
import SwiftUI
import FusionCore

/// Coalesces follow-to-latest layout work without coalescing the transcript
/// itself. A growing response can publish many deltas in one display interval;
/// only the newest anchor request remains useful by the time SwiftUI lays out.
@MainActor
final class ChatLatestScrollScheduler {
    static let cadence: Duration = .milliseconds(80)

    private var owner: ObjectIdentifier?
    private var pending: (@MainActor () -> Void)?
    private var delivery: Task<Void, Never>?

    func bind(to owner: ObjectIdentifier) {
        guard self.owner != owner else { return }
        cancel()
        self.owner = owner
    }

    func schedule(
        for owner: ObjectIdentifier,
        immediate: Bool = false,
        _ action: @escaping @MainActor () -> Void
    ) {
        guard self.owner == owner else { return }
        pending = action
        if immediate {
            delivery?.cancel()
            delivery = nil
            deliverLatest()
            return
        }
        guard delivery == nil else { return }
        delivery = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.cadence)
            guard !Task.isCancelled else { return }
            self?.deliverLatest()
        }
    }

    func cancel() {
        delivery?.cancel()
        delivery = nil
        pending = nil
    }

    private func deliverLatest() {
        delivery = nil
        let action = pending
        pending = nil
        action?()
    }
}

struct ChatPaneView: View {
#if DEBUG && !FUSION_RELEASE_BUILD
    @MainActor static var primaryActionFrameDidChange: ((UUID, CGRect) -> Void)?
#endif
    @Environment(\.workspacePaneRole) private var paneRole
    @Environment(\.workspaceUsesChatToolbar) private var usesChatToolbar
    @Environment(NativeChatLibraryService.self) private var chats
    @Environment(NativeModelConnectionStore.self) private var modelConnections
    @Environment(NativeChatModelSelectionStore.self) private var chatModels
    @Environment(NativeCodexSubscriptionStore.self) private var codex
    @Environment(NativeClaudeSubscriptionStore.self) private var claude
    @Environment(\.chatGPTConnections) private var chatGPT
    @Bindable var workspace: WorkspaceStore
    let paneID: UUID
    var keyboardFocus: FocusState<PaneKeyboardTarget?>.Binding
    let localWorker: NativeLocalWorkerTaskCoordinator?
    @AppStorage("fusion.native.monospacedComposer") private var monospacedComposer = false
    @AppStorage(NativeSettingsTab.storageKey) private var settingsTab = NativeSettingsTab.models
    @Environment(\.openWindow) private var openWindow
    @Environment(\.fusionReduceMotion) private var reduceMotion
    private let vendorPrograms = NativeVendorProgramSettings.shared
    @ScaledMetric(relativeTo: .body) private var proseSize: CGFloat = 14
    @State private var transcriptScroll = ChatTranscriptScrollState()
    @State private var latestScrollScheduler = ChatLatestScrollScheduler()
    @State private var branchPresentation = ChatBranchPresentationState()
    @State private var showsComposerDetails = false
    @State private var composerHistoryPreview: NativeComposerContextPreview.History?
    @State private var measuredComposerHistory: ComposerHistoryRevision?

    private struct ComposerHistoryRevision: Equatable {
        let threadID: UUID?
        let threadRevision: UInt64?
        let transcriptRevision: UInt64?
        let canProject: Bool
    }
    @State private var skillList = NativeSkillSlashList()
    @State private var projectMention = NativeProjectMention()
    @State private var skillDraftReviewer = NativeSkillDraftReviewer()
    @State private var composerRowIsNarrow = false
    @State private var showsApprovalPicker = false
    @State private var showsProjectChatContext = false
    @State private var projectChatContextIssue: String?
    @State private var showingAnswerDetails: UUID?
    @State private var thinkingExpansionByExecution: [String: Bool] = [:]
    @State private var hoveredMessage: UUID?
    @State private var reviewedCode: NativeReviewedCodeRequest?
    @State private var chatErrorShakeCount = 0
    @State private var baselineThreadID: UUID?
    @State private var baselineMessageIDs: Set<UUID> = []
    @State private var hasRecordedBaseline = false
    @FocusState private var focusedMessageCopy: UUID?
    @FocusState private var focusedMessageActions: UUID?

    private func selectedChatIsArchived(_ chat: NativeChatPaneStore) -> Bool {
        chat.selectedThreadID.map { chats.archivedChatIDs.contains($0) } ?? false
    }
#if FUSION_VISUAL_QA_PROFILE
    @State private var sourceInspectionFixtureIsSaving = false
    @State private var sourceInspectionFixtureResult: NativeQASourceInspectionFixture.Result?
    @State private var sourceInspectionFixtureError: String?
#endif

    private var transcriptCoordinateSpace: String { "chat-transcript-\(paneID.uuidString)" }
    private var latestAnchor: String { "chat-latest-\(paneID.uuidString)" }

    var body: some View {
        if let chat = workspace.chatStore(for: paneID) {
            VStack(spacing: 0) {
                if let linkedPhones = workspace.linkedPhoneHost, let threadID = chat.selectedThreadID,
                   let run = linkedPhones.visibleRuns.first(where: { $0.threadID == threadID }) {
                    NativeLinkedPhoneRunBar(phoneName: run.phoneName, modelName: run.modelName) {
                        linkedPhones.stopPhoneRun(threadID: threadID)
                    }
                    .padding(.horizontal, Spectrum.Space.sm)
                }
                chatContent(chat)
            }
        } else {
            UnavailableFeatureView(
                title: "Local chat runtime unavailable",
                symbol: "bolt.slash",
                detail: "This pane no longer owns a local runtime session. Close it and add another Chat pane.",
                phase: "Local chat"
            )
        }
    }

    private func dismissBranchNotice(_ threadID: UUID) {
        guard chats.thread(id: threadID)?.lineage != nil,
              workspace.chatApprovalPreferences.dismissBranchNotice(
                for: .init(ownerID: chats.ownerID, threadID: threadID)) else {
            workspace.errorMessage = "The branch notice could not be saved. Try again."
            return
        }
    }

    private func chatContent(_ chat: NativeChatPaneStore) -> some View {
#if DEBUG && !FUSION_RELEASE_BUILD
        ChatStreamingPerformance.bodyEvaluated?("pane")
        ChatStreamingPerformance.bodyEvaluated?("header")
#endif
        let selectedThread = chat.selectedThreadID.flatMap(chats.thread(id:))
        let contextStatus = ChatContextStatusPresentation(accounting: chat.contextAccounting,
            runtime: chat.retainedContextAccounting, subscriptionDispatch: chat.subscriptionDispatchGroup)
        let runtimeContextStatus = ChatRuntimeContextPresentation(
            isRunning: chat.isRunning,
            contextProgress: chat.contextProgress,
            accounting: chat.retainedContextAccounting
        )
        let selectedProvider = chatModels.provider(for: modelSelectionKey(chat))
        let blockedVendor = blockedVendorPresentation(for: selectedProvider)
        let selectedChoice = chatModels.choice(for: modelSelectionKey(chat))
        let canProjectHistory = !chat.isRunning && (selectedThread.map {
            !chats.usesFolderStorage || chats.canStartRun(threadID: $0.id)
        } ?? true)
        let composerHistoryRevision = ComposerHistoryRevision(threadID: selectedThread?.id,
            threadRevision: selectedThread?.revision,
            transcriptRevision: selectedThread == nil ? chat.transcriptRevision : nil, canProject: canProjectHistory)
        let contextCapacity = selectedChoice.flatMap { choice in
            try? modelConnections.chatConfiguration(choice: choice, refreshNetwork: false).contextCapacity
        }
        let composerPolicy = selectedProvider.isSubscription ? nil :
            try? NativeChatContextBudgetPolicy.resolve(contextCapacity, purpose: .conversation)
        let currentHistory = measuredComposerHistory == composerHistoryRevision ? composerHistoryPreview : nil
        let composerContextPreview = NativeComposerContextPreview(prompt: chat.composerPrompt,
            attachments: chat.composerAttachments, skillBytes: chat.composerSkillBytes,
            history: currentHistory,
            policy: composerPolicy,
            toolDefinitions: workspace.composerToolDefinitions(paneID: paneID, provider: selectedProvider))
        let selectedRouteMatches = selectedChoice?.provider == chat.activeProvider?.kind &&
            selectedChoice?.modelID == chat.activeProvider?.modelId &&
            selectedChoice?.endpoint == chat.activeProvider?.baseUrl
        let contextRemaining = ChatContextRemainingPresentation(accounting: chat.contextAccounting,
            selectedProvider: selectedProvider,
            selectedProviderID: selectedRouteMatches ? selectedChoice?.provider.rawValue : nil,
            selectedModelID: selectedRouteMatches ? selectedChoice?.modelID : nil,
            selectedManualLimit: selectedChoice?.manualContextLimit,
            selectedAdvertisedLimit: selectedChoice?.lastReportedContextLimit)
        let codexUsage = selectedProvider == .codex ? ChatCodexContextUsagePresentation(
            group: chat.subscriptionDispatchGroup, threadID: chat.selectedThreadID,
            selectionGeneration: chat.selectionGeneration, selectedModelID: selectedChoice?.modelID,
            selectedConnectionID: selectedCodexAdmissionID(for: modelSelectionKey(chat))) : nil
        let rollingCheckpoint = chat.selectedThreadID.flatMap { chats.folderRollingCheckpoints[$0] }
        let rollingMarker = rollingCheckpoint.map(ChatCompactionMarker.init)
        let checkpoints = rollingMarker.map { [$0] } ??
            (chat.selectedThreadID.map { chats.contextCheckpoints(for: $0).map(ChatCompactionMarker.init) } ?? [])
        let checkpointInTail = ChatCompactionEligibility.checkpointInLoadedTail(
            checkpoints.last?.throughMessageID, coveredMessages: rollingCheckpoint?.cursor.messageCount,
            totalMessages: chat.selectedThreadID.flatMap(chats.folderMessageCount(threadID:)),
            loadedMessages: selectedThread?.messages.count ?? 0)
        let canCompact = ChatCompactionEligibility.canOfferManualCompact(
            thread: selectedThread, checkpointMessageID: checkpointInTail, provider: selectedProvider,
            historyTokens: composerContextPreview.history,
            capacity: composerContextPreview.capacity,
            historyRequiresPreparation: currentHistory?.requiresPreparation == true)
        let contextMemoryUnavailable = chats.contextMemoryUnavailable
        let projectToolPresentation = workspace.projectToolPresentation(paneID: paneID)
        let lineage = selectedThread.flatMap {
            ChatLineagePresentation(
                thread: $0,
                parent: $0.lineage.flatMap { chats.thread(id: $0.parentThreadID) }
            )
        }
        let showsLineageNotice = lineage != nil && selectedThread.map {
            !workspace.chatApprovalPreferences.isBranchNoticeDismissed(
                for: .init(ownerID: chats.ownerID, threadID: $0.id))
        } == true
        let presentedEditSessionID = branchPresentation.editSession?.id
        let showsWelcome = chat.transcriptItems.isEmpty && !chat.hasDisplayedStreamingResponse &&
            !chat.isRunning && !chat.showsArchiveHistoryPaging && chat.errorMessage == nil &&
            chat.runtimeCleanupPresentation == nil
        let usageNotice = NativeModelLimitNotice(chat: chat, estimatedInputTokens: chat.hasComposerInput && !chat.isRunning
            ? composerContextPreview.estimatedInput : nil)
        let hasBlockingUsageNotice = chat.modelUsageLimitReached || chat.modelUsage?.currentLimitError == .dailyLimitReached ||
            chat.errorMessage == NativeModelUsageError.dailyLimitReached.localizedDescription ||
            chat.errorMessage == NativeModelUsageError.limitReached.localizedDescription
        return VStack(spacing: 0) {
            if !usesChatToolbar {
                HStack(spacing: 8) {
                    Button { workspace.focus(paneID) } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "bubble.left.and.bubble.right")
                                .foregroundStyle(Spectrum.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                if let selectedThread {
                                    Text(selectedThread.title)
                                        .font(.system(size: 13, weight: .medium))
                                        .lineLimit(1)
                                }
                                if let lineage, showsLineageNotice {
                                    Label(lineage.text, systemImage: lineage.systemImage)
                                        .font(.caption)
                                        .foregroundStyle(Spectrum.secondary)
                                        .lineLimit(1)
                                        .accessibilityLabel(lineage.text)
                                    Text(ChatBranchAccessibility.provenanceNotice)
                                        .font(.caption2)
                                        .foregroundStyle(Spectrum.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focusable()
                    .focused(keyboardFocus, equals: .header(paneID))
                    .focusEffectDisabled()
                    .fusionKeyboardFocusRing(isFocused: keyboardFocus.wrappedValue == .header(paneID), cornerRadius: Spectrum.Radius.md)
                    .accessibilityLabel("Focus chat: \(selectedThread?.title ?? "New chat")")
                    .help(selectedThread?.title ?? "New chat")
                    Spacer()
                    if showsLineageNotice, let selectedThread {
                        Button("Dismiss", systemImage: "xmark") {
                            dismissBranchNotice(selectedThread.id)
                        }
                        .labelStyle(.iconOnly)
                        .help("Dismiss branch notice")
                        .frame(width: 24, height: 24)
                        .accessibilityLabel("Dismiss")
                        .accessibilityIdentifier("chat.branchNotice.dismiss")
                    }
                    WorkspaceChatActions(workspace: workspace, paneID: paneID, chat: chat, localWorker: localWorker) {
                        EmptyView()
                    } title: {
                        Label("Chat actions", systemImage: "ellipsis.circle")
                            .labelStyle(.iconOnly)
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .accessibilityLabel("Chat actions")
                    if let pane = workspace.layout.panes.first(where: { $0.id == paneID }) {
                        WorkspacePaneHeader(workspace: workspace, pane: pane, keyboardFocus: keyboardFocus).actions
                    }
                }
                .padding(.horizontal, 12)
                .frame(minHeight: Spectrum.Metric.header)
                .background(paneRole.background)
                Rectangle().fill(Spectrum.separator).frame(height: 1)
            } else if let lineage, showsLineageNotice, let selectedThread {
                HStack(alignment: .top, spacing: Spectrum.Space.sm) {
                    VStack(alignment: .leading, spacing: 2) {
                        Label(lineage.text, systemImage: lineage.systemImage)
                            .font(.caption)
                        Text(ChatBranchAccessibility.provenanceNotice).font(.caption2)
                    }
                    Spacer(minLength: 0)
                    Button("Dismiss", systemImage: "xmark") {
                        dismissBranchNotice(selectedThread.id)
                    }
                    .labelStyle(.iconOnly)
                    .help("Dismiss branch notice")
                    .frame(width: 24, height: 24)
                    .accessibilityLabel("Dismiss")
                    .accessibilityIdentifier("chat.branchNotice.dismiss")
                }
                .foregroundStyle(Spectrum.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(Spectrum.Space.sm)
            }

            if workspace.branchFullAccessNeedsConfirmation(paneID: paneID) {
                HStack(spacing: Spectrum.Space.sm) {
                    NativeDismissibleNoticeStrip(identity: "branchFullAccess:\(chat.selectedThreadID?.uuidString ?? "")") {
                    Text("This branch uses Approve for me. Confirm Full access separately for this chat.")
                        .font(.caption)
                        .foregroundStyle(Spectrum.secondary)
                    }
                    Button("Review Full access") {
                        workspace.chooseChatApprovalMode(.fullAccess, paneID: paneID,
                            threadID: chat.selectedThreadID, selectionGeneration: chat.selectionGeneration)
                    }
                    .buttonStyle(.link)
                    .accessibilityIdentifier("chat.branch.reviewFullAccess")
                    .disabled(chat.isRunning || workspace.isInputFrozen)
                    .help("This branch uses Approve for me. Confirm Full access separately for this chat.")
                    .accessibilityHint("This branch uses Approve for me. Confirm Full access separately for this chat.")
                }
                .padding(.horizontal, Spectrum.Space.sm)
                .padding(.vertical, Spectrum.Space.xs)
            }

            if let reason = chats.recoveryReason {
                NativeChatRecoveryNotice(
                    reason: reason,
                    isRecovering: chats.isRecovering,
                    retry: {
                        Task { @MainActor in await chats.retryRecovery() }
                    }
                )
            }

            if showsWelcome { Spacer(minLength: 0) }

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: Spectrum.Space.xxl) {
#if DEBUG && !FUSION_RELEASE_BUILD
                        let _ = ChatStreamingPerformance.bodyEvaluated?("transcript")
#endif
                        if chat.showsArchiveHistoryPaging {
                            archiveHistoryPagingControl(chat)
                        }
                        if let rollingMarker, !chat.transcriptItems.contains(where: { item in
                            if case .message(let message, _) = item {
                                return message.id == rollingMarker.throughMessageID
                            }
                            return false
                        }) {
                            compactionMarker(rollingMarker)
                        }
                        if chat.transcriptItems.isEmpty && !chat.hasDisplayedStreamingResponse {
                            emptyState(chat)
                        }
                        let completedCommandOutputMessageID = chat.completedCommandOutputMessageID(
                            for: workspace.agentAccess(for: paneID).commandOutputOwner)
                        let interruptedCommandOutputExecutionID = chat.interruptedCommandOutputExecutionID(
                            for: workspace.agentAccess(for: paneID).commandOutputOwner)
                        if !chat.transcriptItems.isEmpty {
                            LazyVStack(alignment: .leading, spacing: Spectrum.Space.xxl) {
                                ForEach(chat.transcriptItems) { item in
                                    transcriptItemView(item, chat: chat, checkpoints: checkpoints,
                                        commandOutputMessageID: completedCommandOutputMessageID,
                                        interruptedCommandOutputExecutionID: interruptedCommandOutputExecutionID)
                                }
                            }
                        }
                        let executionID = streamingExecutionID(chat)
                        StreamingChatMessage(message: chat.streamingMessage, proseSize: proseSize,
                            browserSources: streamingBrowserSources(chat, executionID: executionID),
                            thinkingExpansion: thinkingExpansion(executionID), onOpenWebLink: { [threadID = chat.selectedThreadID, generation = chat.selectionGeneration] url in
                            guard let threadID else { return }
                            workspace.openChatWebSource(url, chat: chat, chatPaneID: paneID,
                                threadID: threadID, selectionGeneration: generation)
                        }) {
                            let signal = transcriptSignal(chat)
                            guard let request = transcriptScroll.update({ $0.observeContent(signal) }) else { return }
                            requestLatestScroll(proxy, chat: chat, request: request)
                        }
                        if let progress = runtimeContextStatus.progress {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text(progress.displayText)
                                    .foregroundStyle(Spectrum.secondary)
                            }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(progress.accessibilityLabel)
                            .accessibilityIdentifier("chat.contextProgress")
                        } else if !chat.hasDisplayedStreamingResponse && chat.isRunning && chat.toolActivity == nil {
                            ChatReplyWaitingView(connectionMessage: chat.connectionQueueMessage)
                        }
                        if chat.isRunning, let activity = chat.toolActivity {
                            HStack(spacing: 8) {
                                Image(systemName: "wrench.and.screwdriver")
                                    .foregroundStyle(Spectrum.info)
                                Text(activity)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 8)
                                ProgressView().controlSize(.small)
                                    .accessibilityHidden(true)
                            }
                            .font(.caption)
                            .padding(8)
                            .background(Spectrum.raised, in: RoundedRectangle(cornerRadius: 8))
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(activity)
                            .help(activity)
                        }
                        if chat.isRunning, completedCommandOutputMessageID == nil,
                           workspace.chatProjectMatchesSelection(paneID: paneID),
                           workspace.agentAccess(for: paneID).hasCommandOutput(for: workspace.projects?.selection,
                               publication: chat.displayedWorkspacePublication),
                           let output = workspace.agentAccess(for: paneID).lastCommandOutput {
                            ChatCommandOutputCard(
                                output: output,
                                status: workspace.agentAccess(for: paneID).lastCommandStatus ?? .resultUnverified,
                                cleanupPending: chat.runtimeCleanupPresentation != nil,
                                command: workspace.agentAccess(for: paneID).lastCommand,
                                verifiedChangeSummary: workspace.agentAccess(for: paneID).lastVerifiedChangeSummary
                            )
                            .id(workspace.agentAccess(for: paneID).lastCommandOutputID)
                        }
#if FUSION_VISUAL_QA_PROFILE
                        // Render the production component without inventing native receipts.
                        // This exact fixture chat is available only in the private QA build.
                        if selectedThread?.title == "Show presentation fixtures." {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Presentation fixtures — no commands executed")
                                    .font(.caption).foregroundStyle(Spectrum.secondary)
                                ChatCommandOutputCard(output: "Fixture output\nNo command was executed.", status: .running, cleanupPending: false)
                                ChatCommandOutputCard(output: "Fixture output\nNo command was executed.", status: .completed, cleanupPending: false)
                                ChatCommandOutputCard(output: "Fixture output\nNo command was executed.", status: .cancelled, cleanupPending: false)
                                Text("Saved history presentation fixture — no tool executed or saved")
                                    .font(.caption).foregroundStyle(Spectrum.secondary)
                                ChatToolHistoryVisualFixtureView()
                            }
                        }
                        if ProcessInfo.processInfo.environment["FUSION_QA_78A_SCREEN"] == nil {
                            VStack(alignment: .leading, spacing: 5) {
                                Button(sourceInspectionFixtureResult == nil ?
                                       "Create saved source-inspection fixture" : "Select saved source-inspection fixture") {
                                    createSourceInspectionFixture(chat)
                                }
                                .disabled(sourceInspectionFixtureIsSaving || chats.state != .ready || chat.isRunning)
                                .accessibilityIdentifier("chat.qaSavedSourceInspectionFixture")
                                Text("Private QA only · synthetic saved receipts · no model or tool executed")
                                    .foregroundStyle(Spectrum.secondary)
                                if let result = sourceInspectionFixtureResult {
                                    Text("Folder to open through Projects: \(result.root.path)")
                                        .textSelection(.enabled)
                                        .accessibilityIdentifier("chat.qaSourceInspectionRoot")
                                }
                                if let sourceInspectionFixtureError {
                                    Text("Fixture unavailable: \(sourceInspectionFixtureError) Folder retained at \(NativeQASourceInspectionFixture.fixtureRoot.path)")
                                        .foregroundStyle(Spectrum.warning)
                                        .textSelection(.enabled)
                                }
                            }
                            .font(.caption)
                            .padding(8)
                            .background(Spectrum.raised, in: RoundedRectangle(cornerRadius: 8))
                        }
#endif
                        Color.clear
                            .frame(height: 1)
                            .id(latestAnchor)
                            .background {
                                GeometryReader { geometry in
                                    Color.clear.preference(
                                        key: ChatTranscriptBottomPreferenceKey.self,
                                        value: geometry.frame(in: .named(transcriptCoordinateSpace)).maxY
                                    )
                                }
                            }
                    }
                    .frame(maxWidth: Spectrum.Metric.threadWidth, alignment: .leading)
                    .padding(.horizontal, Spectrum.Space.lg)
                    .padding(.top, showsWelcome ? Spectrum.Space.md : Spectrum.Space.xxl)
                    .padding(.bottom, Spectrum.Space.xxl)
                    .frame(maxWidth: .infinity, alignment: .center)
                }
                .coordinateSpace(name: transcriptCoordinateSpace)
                .background {
                    GeometryReader { geometry in
                        Color.clear.preference(
                            key: ChatTranscriptViewportPreferenceKey.self,
                            value: geometry.size.height
                        )
                    }
                }
                .onPreferenceChange(ChatTranscriptViewportPreferenceKey.self) {
                    guard let height = $0, height.isFinite,
                          transcriptScroll.viewportHeight != height else { return }
                    transcriptScroll.viewportHeight = height
                    observeTranscriptGeometry(chat, proxy: proxy)
                }
                .onPreferenceChange(ChatTranscriptBottomPreferenceKey.self) { bottomPosition in
                    guard let bottomPosition, bottomPosition.isFinite,
                          transcriptScroll.bottomPosition != bottomPosition else { return }
                    transcriptScroll.bottomPosition = bottomPosition
                    observeTranscriptGeometry(chat, proxy: proxy)
                }
                .onChange(of: durableTranscriptSignal(chat), initial: true) { _, _ in
                    let signal = transcriptSignal(chat)
                    guard let request = transcriptScroll.update({ $0.observeContent(signal) }) else { return }
                    // scrollTo does not alter first responder, so incoming
                    // output never steals focus or selection from the composer.
                    requestLatestScroll(proxy, chat: chat, request: request)
                }
                .onChange(of: chat.selectedThreadID) { _, _ in
                    latestScrollScheduler.cancel()
                    showingAnswerDetails = nil
                    thinkingExpansionByExecution.removeAll()
                    let signal = transcriptSignal(chat)
                    if let request = transcriptScroll.update({ $0.resetForSelection(signal) }) {
                        requestLatestScroll(proxy, chat: chat, request: request, immediate: true)
                    }
                }
                .onChange(of: ObjectIdentifier(chat), initial: true) { _, identity in
                    guard workspace.chatStore(for: paneID) === chat else { return }
                    latestScrollScheduler.bind(to: identity)
                    chat.localSendAccepted = { [weak scroll = transcriptScroll] in scroll?.followLocalSend() }
                }
                .onChange(of: transcriptScroll.localSendRequest) { _, request in
                    guard let request else { return }
                    requestLatestScroll(proxy, chat: chat, request: request, immediate: true)
                }
                .overlay {
                    ChatScrollIntentMonitor(
                        isNearLatest: false,
                        readIsNearLatest: { isTranscriptNearLatest },
                        onUserScrollBegan: { admitUserScroll() },
                        onUserScrollEnded: { settleUserScroll() },
                        onScrollPositionChanged: { isNearLatest in
                            transcriptScroll.update { $0.observePhysicalScrollPosition(isNearLatest: isNearLatest) }
                        }
                    )
                        .allowsHitTesting(false)
                }
                .overlay(alignment: .bottomTrailing) {
                    if !transcriptScroll.isFollowing {
                        Button("Return to Latest", systemImage: "arrow.down.to.line") {
                            let request = transcriptScroll.update { $0.returnToLatest() }
                            requestLatestScroll(proxy, chat: chat, request: request, immediate: true)
                        }
                        .buttonStyle(.fusionProminent)
                        .controlSize(.small)
                        .padding(12)
                        .accessibilityLabel("Return to latest chat message")
                    }
                }
            }

            .fixedSize(horizontal: false, vertical: showsWelcome)

            if showsWelcome && usesChatToolbar { Spacer(minLength: 0) }

            if let reviewOwner = workspace.inlineAgentMutationReviewOwner(for: paneID),
               let review = reviewOwner.pendingReview {
                NativeAgentMutationReviewView(review: review, decide: { approved in
                    reviewOwner.resolveReview(id: review.id, approved: approved)
                }, stop: { workspace.stopAgentReview(id: review.id) },
                   isSavingDecision: reviewOwner.isSavingReviewDecision,
                   hunkPlan: reviewOwner.pendingHunkPlan,
                   onApplyHunks: { reviewOwner.approveHunkReview(id: review.id, hunkIDs: $0) },
                   onRejectHunks: { reviewOwner.resolveHunkReview(id: review.id, hunkIDs: nil) },
                   isInline: true)
                    .id(review.id)
                    .frame(maxHeight: 450)
                    .padding(.horizontal, Spectrum.Space.lg)
                    .layoutPriority(1)
                    .accessibilityIdentifier("chat.agentMutationReview")
                    .onAppear { workspace.pinInlineAgentMutationReview(id: review.id, paneID: paneID) }
            }

            VStack(alignment: .leading, spacing: 4) {
              VStack(alignment: .leading, spacing: 8) {
                if chat.browserNavigationReview.pending != nil {
                    BrowserNavigationQuestionView(review: chat.browserNavigationReview)
                } else if let cleanup = chat.runtimeCleanupPresentation {
                    NativeDismissibleNoticeStrip(identity: "runtimeCleanup:\(cleanup.headline):\(cleanup.detail)") {
                        runtimeCleanupStatus(cleanup, modelProblem: workspace.codexProjectModelProblem(paneID: paneID))
                    }
                } else if let blockedVendor, let message = blockedVendor.chatBannerText {
                    HStack(alignment: .top, spacing: 8) {
                        NativeDismissibleNoticeStrip(identity: "vendor:\(selectedProvider):\(message)") {
                        Label(message, systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(Spectrum.warning)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("chat.vendorRouteBlocked")
                        }
                        Spacer(minLength: 8)
                        if let command = blockedVendor.commandToCopy {
                            Button("Copy command") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(command, forType: .string)
                            }
                            .accessibilityIdentifier("chat.vendorRouteCopyCommand")
                            .help(message)
                            .accessibilityHint(message)
                        }
                        Button("Open Models") {
                            settingsTab = .models
                            openWindow(id: FusionSettingsView.windowID)
                        }
                        .accessibilityIdentifier("chat.vendorRouteOpenModels")
                        .help(message)
                        .accessibilityHint(message)
                    }
                    .padding(10)
                    .background(Spectrum.raised)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                } else if hasBlockingUsageNotice {
                    usageNotice
                } else if let error = chat.errorMessage {
                    NativeDismissibleNoticeStrip(identity: "chatError:\(error)", onDismiss: { chat.dismissError() }) {
                    VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
                        HStack(alignment: .top, spacing: Spectrum.Space.sm) {
                            Label(error, systemImage: "exclamationmark.triangle")
                                .font(.caption)
                                .foregroundStyle(Spectrum.warning)
                                .textSelection(.enabled)
                            Spacer(minLength: Spectrum.Space.sm)
                        }
                        if chat.errorIsContextLimit {
                            Button("Open model limits") {
                                settingsTab = .models
                                openWindow(id: FusionSettingsView.windowID)
                            }
                            .buttonStyle(.link)
                            .controlSize(.small)
                            .accessibilityIdentifier("chat.banner.openModelLimits")
                        }
                    }
                    .padding(Spectrum.Space.md)
                    .background(Spectrum.raised, in: RoundedRectangle(cornerRadius: Spectrum.Radius.md, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: Spectrum.Radius.md, style: .continuous)
                            .strokeBorder(Spectrum.subtleSeparator, lineWidth: 1)
                            .allowsHitTesting(false)
                    }
                    }
                    .fusionErrorShake(trigger: chatErrorShakeCount)
                } else if let truncation = chat.serverTruncationNotice {
                    NativeDismissibleNoticeStrip(identity: "serverTruncation:\(truncation)", onDismiss: { chat.dismissServerTruncationNotice() }) {
                        Text(truncation)
                            .font(.caption)
                            .foregroundStyle(Spectrum.secondary)
                            .accessibilityIdentifier("chat.banner.serverTruncation")
                    }
                } else if let problem = workspace.codexProjectModelProblem(paneID: paneID) {
                    NativeDismissibleNoticeStrip(identity: "codexModel:\(problem)") {
                    Text(problem)
                        .font(.caption)
                        .foregroundStyle(Spectrum.warning)
                        .accessibilityIdentifier("chat.codexProjectModelProblem")
                    }
                } else if let notice = workspace.subscriptionAttachmentNotice(paneID: paneID, chat: chat)
                    ?? chat.localImageAttachmentNotice {
                    NativeDismissibleNoticeStrip(identity: "attachmentCompatibility:\(notice)") {
                        Text(notice).font(.caption).foregroundStyle(Spectrum.warning)
                            .accessibilityIdentifier("chat.composer.attachmentCompatibility")
                    }
                } else if chat.hasComposerInput, let notice = chat.providerCapabilityNotice {
                    NativeDismissibleNoticeStrip(identity: "capability:\(notice)") {
                    Text(notice)
                        .font(.caption)
                        .foregroundStyle(Spectrum.secondary)
                        .accessibilityIdentifier("chat.providerCapabilityNotice")
                    }
                } else if chats.folderThreadNearCapacity(chat.selectedThreadID) {
                    NativeDismissibleNoticeStrip(identity: "folderNearCapacity:\(chat.selectedThreadID?.uuidString ?? "")") {
                    Label("This chat is nearing 100,000 messages. You can still read it. Start another chat to keep sending.",
                          systemImage: "externaldrive.badge.exclamationmark")
                        .font(.caption)
                        .foregroundStyle(Spectrum.warning)
                        .accessibilityIdentifier("chat.folderMessageLimitWarning")
                    }
                } else {
                    usageNotice
                }

                if let context = chat.fileAssistance?.contextPresentation {
                    HStack(alignment: .top, spacing: Spectrum.Space.xs) {
                        fileAssistanceStatusCard(context)
                        Button("Remove file context", systemImage: "xmark.circle.fill") {
                            chat.fileAssistance?.invalidate()
                        }
                        .labelStyle(.iconOnly).buttonStyle(.plain)
                        .frame(width: Spectrum.Metric.control, height: Spectrum.Metric.control)
                        .disabled(chat.isRunning)
                    }
                    fileAssistanceError(chat)
                } else if !chatModels.provider(for: modelSelectionKey(chat)).isSubscription {
                    fileAssistanceError(chat)
                }

                if let threadID = chat.selectedThreadID, chats.archivedChatIDs.contains(threadID) {
                    HStack(spacing: Spectrum.Space.sm) {
                        Text("This chat is archived.")
                            .font(.caption).foregroundStyle(Spectrum.secondary)
                        Spacer(minLength: Spectrum.Space.xs)
                        Button("Restore chat") {
                            workspace.setChatListFlag(.archived, value: false, threadID: threadID)
                        }
                        .disabled(!workspace.canUseChatLibrary || workspace.hasPendingConfirmation ||
                            !chats.canChangeListFlags(threadID: threadID))
                        .accessibilityIdentifier("chat.archived.restore")
                    }
                } else {
                    projectChatContextControls(chat)
                    NativeComposerAttachmentList(chat: chat)
                    NativeSkillChips(chat: chat, provider: selectedProvider)
                    if chat.hasComposerInput && !chat.isRunning && chat.localImageAttachmentNotice == nil && composerContextPreview.needsCompaction {
                        NativeComposerContextPreviewRow(preview: composerContextPreview, compact: nil)
                    }
                    if !selectedProvider.isSubscription && selectedThread != nil && (canCompact || chat.compactionStatus != nil) {
                        compactionControls(chat, canCompact: canCompact)
                    }
                    unassignedChatScope(chat)
                    if workspace.hasQueuedFollowup(chat) {
                        HStack(spacing: Spectrum.Space.sm) {
                            Text("Follow-up queued")
                                .font(.caption)
                            Spacer(minLength: 0)
                            Button("Edit") {
                                workspace.cancelQueuedFollowup(chat)
                                keyboardFocus.wrappedValue = .composer(paneID)
                            }
                            Button("Remove from queue", systemImage: "xmark") {
                                workspace.cancelQueuedFollowup(chat)
                            }
                            .labelStyle(.iconOnly)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("chat.followupQueued")
                    }
                    if let loss = workspace.lostChatProjectAccess(for: chat) {
                        HStack(spacing: Spectrum.Space.sm) {
                            Text("Folder unavailable")
                                .foregroundStyle(Spectrum.warning)
                                .accessibilityIdentifier("chat.composer.sendUnavailable")
                                .help(loss.message)
                            Button("Reconnect") { workspace.regrantLostProjectAccess(from: chat, loss: loss) }
                                .disabled(!workspace.canOpenProject(from: chat, allowReopen: true))
                                .accessibilityIdentifier("chat.reconnectProjectAccess")
                        }
                        .font(.caption)
                    } else if let reason = workspace.chatSendUnavailableReason(from: paneID) {
                        Text(reason)
                            .font(.caption)
                            .foregroundStyle(Spectrum.secondary)
                            .accessibilityIdentifier("chat.composer.sendUnavailable")
                    }
                    composerInput(chat)

                    awayRoutePrompt(chat)

                    HStack(spacing: Spectrum.Space.xs) {
                        NativeComposerAttachmentPicker(chat: chat, ownerID: chats.ownerID,
                            workspace: workspace, paneID: paneID,
                            canUseFileAssistance: !chatModels.provider(for: modelSelectionKey(chat)).isSubscription
                                && chat.fileAssistance?.contextPresentation == nil,
                            manageSkills: { settingsTab = .skills; openWindow(id: FusionSettingsView.windowID) })
                        NativeRunbookComposer(chat: chat, workspace: workspace)
                        composerAccessControl(chat, presentation: projectToolPresentation)
                        Spacer(minLength: Spectrum.Space.xs)
                        ChatComposerContextControl(remaining: contextRemaining, usage: codexUsage) {
                            showsComposerDetails.toggle()
                        }
                        .popover(isPresented: $showsComposerDetails, arrowEdge: .top) {
                            ScrollView {
                            VStack(alignment: .leading, spacing: Spectrum.Space.md) {
                                NativeComposerContextInspector(chat: chat, preview: composerContextPreview)
                                if let codexUsage {
                                    Text(codexUsage.label).font(.caption).foregroundStyle(Spectrum.secondary)
                                }
                                if let status = workspace.agentAccess(for: paneID).mutationStatus {
                                    Text(status).font(.caption).foregroundStyle(Spectrum.secondary).textSelection(.enabled)
                                }
                                if contextStatus != nil || contextMemoryUnavailable {
                                    ChatContextStatusView(
                                        presentation: contextStatus,
                                        memoryUnavailable: contextMemoryUnavailable,
                                        verifyContextCapacity: chatModels.provider(for: modelSelectionKey(chat)) == .litellm &&
                                            NativeLiteLLMQwenFamily.matching(chatModels.modelID(for: .litellm, local: modelConnections, chat: modelSelectionKey(chat))) == .qwen38
                                            ? { settingsTab = .models; openWindow(id: FusionSettingsView.windowID) } : nil
                                    )
                                }
                                if let accounting = runtimeContextStatus.accounting {
                                    DisclosureGroup("Context usage") {
                                        Text(accounting.displayText)
                                            .padding(.top, Spectrum.Space.xs)
                                            .textSelection(.enabled)
                                            .accessibilityLabel(accounting.accessibilityLabel)
                                    }
                                    .font(.caption)
                                    .foregroundStyle(Spectrum.secondary)
                                    .accessibilityIdentifier("chat.contextSummaryAccounting")
                                    .help(accounting.accessibilityLabel)
                                }
                                if chatModels.provider(for: modelSelectionKey(chat)).isSubscription {
                                    Text(projectToolPresentation.summary(
                                        approvalMode: workspace.agentAccess(for: paneID).approvalMode,
                                        allowsEditing: workspace.agentAccess(for: paneID).isEnabled(for: workspace.projects?.selection) && workspace.agentAccess(for: paneID).allowsEditing,
                                        allowsCommands: workspace.agentAccess(for: paneID).allowsCommands
                                    ))
                                    .font(.caption)
                                    .foregroundStyle(Spectrum.secondary)
                                    .textSelection(.enabled)
                                }
                                if contextStatus == nil && !contextMemoryUnavailable && runtimeContextStatus.accounting == nil &&
                                    !chatModels.provider(for: modelSelectionKey(chat)).isSubscription {
                                    Text("Context details appear after the first request.")
                                        .font(.caption)
                                        .foregroundStyle(Spectrum.secondary)
                                }
                            }
                            .padding(Spectrum.Space.lg)
                            }
                            .frame(width: 360, height: 420)
                        }
                        WorkspaceChatModelPicker(workspace: workspace, paneID: paneID, chat: chat)
                        primaryAction(chat)
                    }
                    .environment(\.composerRowIsNarrow, composerRowIsNarrow)
                    .onGeometryChange(for: Bool.self) { $0.size.width < ComposerRowIsNarrow.width } action: { composerRowIsNarrow = $0 }
                }

              }
              .chatComposerSurface(isFocused: keyboardFocus.wrappedValue == .composer(paneID))
              .modifier(NativeSkillListModifier(list: skillList, chat: chat,
                  canPresent: !selectedChatIsArchived(chat)) { pickFromList($0, chat: chat) })
              .onChange(of: NativeProjectMention.input(workspace: workspace, chat: chat), initial: true) { _, input in
                  if selectedChatIsArchived(chat) { projectMention.close() }
                  else { projectMention.update(input, workspace: workspace) }
              }
              .onChange(of: selectedChatIsArchived(chat)) { _, archived in
                  if archived { projectMention.close() }
              }
              .onDisappear { projectMention.close() }
              .overlay(alignment: .top) {
                  FusionMotionPresence(isPresented: !selectedChatIsArchived(chat) && projectMention.isOpen) {
                      NativeProjectMentionList(list: projectMention) { item in
                          if !selectedChatIsArchived(chat),
                             projectMention.pick(item, workspace: workspace, chat: chat) {
                              keyboardFocus.wrappedValue = .composer(paneID)
                          }
                      }
                      .fixedSize(horizontal: false, vertical: true)
                  }
                  .alignmentGuide(.top) { $0[.bottom] + Spectrum.Space.sm }
              }

            }
            .frame(maxWidth: Spectrum.Metric.threadWidth)
            .padding(.horizontal, Spectrum.Space.md)
            .padding(.bottom, Spectrum.Space.lg)
            .frame(maxWidth: .infinity, alignment: .center)
            if showsWelcome && !usesChatToolbar { Spacer(minLength: 0) }
        }
#if !FUSION_QA_PROFILE
        .task { await vendorPrograms.prepareOnce() }
#endif
        .task(id: composerHistoryRevision) {
            guard composerHistoryRevision.canProject else { return }
            let projection = await chat.composerHistoryPreview()
            guard !Task.isCancelled else { return }
            composerHistoryPreview = projection
            measuredComposerHistory = composerHistoryRevision
        }
        .modifier(NativeSkillDraftReview(reviewer: skillDraftReviewer, store: chat.extensions) { chats.skillProjects() })
        .sheet(item: $reviewedCode) { request in
            NativeReviewedCodeChangesView(request: request, store: workspace.projectCheckpoints)
        }
        .reviewingExtensionCalls(chat.extensionApproval)
        .sheet(item: Binding(
            get: { workspace.pendingFullAccessConfirmation?.paneID == paneID ? workspace.pendingFullAccessConfirmation : nil },
            set: { if $0 == nil { workspace.cancelFullAccessConfirmation() } }
        ), onDismiss: { workspace.fullAccessWarningDidDismiss(paneID: paneID) }) { confirmation in
            NativeFullAccessConfirmationView(
                onCancel: { workspace.cancelFullAccessConfirmation() },
                onConfirm: { workspace.confirmFullAccess(confirmation) }
            )
        }
        .sheet(item: editSession(sessionID: presentedEditSessionID, chat: chat)) { session in
            ChatEditBranchSheet(
                session: session,
                editedPrompt: editedPrompt(sessionID: session.id),
                actionIsEnabled: !workspace.isInputFrozen &&
                    chats.canMutate &&
                    chat.canEditAndBranch(messageID: session.targetMessageID),
                cancel: { cancelEdit(sessionID: session.id, chat: chat) },
                confirm: { confirmEdit(sessionID: session.id, chat: chat) }
            )
            .onDisappear { editPresentationDidDisappear(sessionID: session.id, chat: chat) }
        }
        .onChange(of: chat.selectedThreadID, initial: true) { _, threadID in
            invalidateEditIfNotOwned(chat, threadID: threadID)
            baselineThreadID = threadID
            baselineMessageIDs = Set(chat.messages.map(\.id))
            hasRecordedBaseline = true
        }
        .onChange(of: chat.errorMessage) { _, next in
            if next != nil { chatErrorShakeCount += 1 }
        }
        .onChange(of: selectedThread?.revision) { _, revision in
            guard let session = branchPresentation.editSession,
                  session.confirmation.sourceThreadRevision != revision else { return }
            invalidateEdit(chat)
        }
        .onChange(of: chat.state) { _, state in
            if state == .closed || chat.isRunning { invalidateEdit(chat) }
        }
        .onChange(of: chats.state) { _, state in
            if state != .ready { invalidateEdit(chat) }
        }
        .onChange(of: chats.canMutate) { _, canMutate in
            if !canMutate { invalidateEdit(chat) }
        }
        .onChange(of: workspace.isInputFrozen) { _, frozen in
            if frozen { invalidateEdit(chat) }
        }
        .onDisappear {
            latestScrollScheduler.cancel()
            invalidateEdit(chat)
        }
    }

    private func composerInput(_ chat: NativeChatPaneStore) -> some View {
#if DEBUG && !FUSION_RELEASE_BUILD
        ChatStreamingPerformance.bodyEvaluated?("composer")
#endif
        let text = draft(chat)
        let font = Font.system(size: proseSize, design: monospacedComposer ? .monospaced : .default)
        return ChatComposerEditor(text: text, font: font, placeholder: "Message the agent…",
            placeholderFont: .system(size: proseSize)) { editor in
            editor
                .disabled(workspace.isInputFrozen || chat.state == .closed)
                .focused(keyboardFocus, equals: .composer(paneID))
                .accessibilityLabel("Message to the agent")
                .background {
                    ChatComposerReturnMonitor(
                        isActive: {
                            !workspace.quickOpen.isPresented && workspace.isPaneVisible(paneID) &&
                            workspace.layout.focusedPaneID == paneID && workspace.chatStore(for: paneID) === chat
                        },
                        onFocus: { workspace.recordKeyboardFocus(paneID) },
                        listKey: { key in
                            projectMention.handle(key, workspace: workspace, chat: chat) {
                                keyboardFocus.wrappedValue = .composer(paneID)
                            } || skillList.handle(key, draft: chat.draft) { pickFromList($0, chat: chat) }
                        },
                        send: { send(chat) }
                    )
                }
        }
    }

    /// The slash text only searched the list, so picking replaces it.
    private func pickFromList(_ skill: NativeSkill, chat: NativeChatPaneStore) {
        guard !workspace.isInputFrozen, !selectedChatIsArchived(chat), chat.canPickSkill else { return }
        draft(chat).wrappedValue = ""
        chat.pick(skill)
        keyboardFocus.wrappedValue = .composer(paneID)
    }

    private func emptyState(_ chat: NativeChatPaneStore) -> some View {
        VStack(alignment: .center, spacing: Spectrum.Space.lg) {
            FusionGlyph()
                .frame(width: 40, height: 40)
            VStack(alignment: .center, spacing: 10) {
                Text("What would you like to work on?")
                    .font(.system(size: 20, weight: .semibold))
                let project = chat.threadProject ?? (chat.selectedThreadID == nil ? workspace.selectedChatProject : nil)
                Text(project.map { "Ask a question about \($0.displayName)." } ??
                    "Ask a question, or open a project to start coding.")
                    .font(.callout)
                    .foregroundStyle(Spectrum.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if modelConnections.isLoaded && !modelConnections.hasSavedModelConnection {
                    Button("Connect a model") { openWindow(id: NativeSetupGuideView.windowID) }
                        .accessibilityIdentifier("chat.connectModel")
                }
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private func archiveHistoryPagingControl(_ chat: NativeChatPaneStore) -> some View {
        HStack(alignment: .center, spacing: 8) {
            if chat.isLoadingEarlierArchiveHistory {
                ProgressView()
                    .controlSize(.small)
                Text("Loading earlier messages…")
                    .foregroundStyle(Spectrum.secondary)
            } else if let error = chat.archiveHistoryErrorMessage {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Spectrum.warning)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if chat.archiveHistoryRetryAvailable {
                    Button("Retry") { loadEarlierArchiveHistory(chat) }
                        .disabled(!chat.canLoadEarlierArchiveHistory)
                        .accessibilityLabel("Retry loading earlier archived messages")
                }
            } else {
                Button("Load Earlier Messages", systemImage: "arrow.up.to.line") {
                    loadEarlierArchiveHistory(chat)
                }
                .disabled(!chat.canLoadEarlierArchiveHistory)
            }
        }
        .font(.caption)
        .frame(maxWidth: .infinity, alignment: .center)
        .accessibilityIdentifier("chat.archiveHistoryPaging")
    }

    private func loadEarlierArchiveHistory(_ chat: NativeChatPaneStore) {
        latestScrollScheduler.cancel()
        transcriptScroll.update { $0.preservePositionForEarlierContent() }
        chat.loadEarlierArchiveHistory()
    }

    private func messageView(
        _ message: NativeChatPaneMessage,
        chat: NativeChatPaneStore,
        metadata: ChatAssistantExecutionPresentation? = nil
    ) -> some View {
        let referenceThreadID = chat.selectedThreadID
        let referenceGeneration = chat.selectionGeneration
        let visibleContent = message.content
        let sshProject = workspace.associatedProject(for: paneID) == nil ? workspace.currentSSHReviewedProject : nil
        let canReviewCode = message.role == .assistant && referenceThreadID != nil &&
            (sshProject != nil || (workspace.sshReviewedProject == nil &&
                workspace.projects?.selection != nil && workspace.chatProjectMatchesSelection(paneID: paneID)))
        let canReviewUntargetedCode = canReviewCode && sshProject == nil &&
            workspace.projects.flatMap { project in
                project.selection.flatMap { selection in
                    codeReviewSelection([.init(text: "")], project: project, selection: selection)
                }
            } != nil
        let originIsCurrent = {
            workspace.chatStore(for: paneID) === chat && chat.selectedThreadID == referenceThreadID &&
                chat.selectionGeneration == referenceGeneration && workspace.isPaneVisible(paneID) &&
                !chat.isRunning && !workspace.isClosed && !workspace.isInputFrozen && !workspace.hasPendingConfirmation &&
                (sshProject.map { workspace.currentSSHReviewedProject == $0 && workspace.associatedProject(for: paneID) == nil }
                    ?? (workspace.sshReviewedProject == nil && workspace.chatProjectMatchesSelection(paneID: paneID))) &&
                chat.messages.contains { $0.id == message.id && $0.content.utf8.elementsEqual(message.content.utf8) }
        }
        let prepareRun: (@MainActor (ShellSnippet) async -> PreparedShellSnippet?)?
        let runSnippet: ((PreparedShellSnippet) -> Void)?
        let reviewChanges: (([ChatReviewedCodeBlock]) -> Void)?
        if canReviewCode {
            prepareRun = { snippet in
                guard originIsCurrent() else { return nil }
                if let sshProject {
                    return await workspace.prepareSSHShellSnippet(snippet, sourcePaneID: paneID, project: sshProject)
                }
                return workspace.prepareShellSnippet(snippet, sourcePaneID: paneID)
            }
            runSnippet = { review in
                guard originIsCurrent() else { return }
                Task { _ = await workspace.runPreparedShellSnippet(review) }
            }
            reviewChanges = { blocks in
                guard originIsCurrent(), let threadID = referenceThreadID else { return }
                if let sshProject {
                    guard blocks.allSatisfy({ $0.pathHint != nil }) else { return }
                    reviewedCode = NativeReviewedCodeRequest(threadID: threadID, messageID: message.id,
                        blocks: blocks, destination: .ssh(sshProject), isCurrent: originIsCurrent)
                    return
                }
                guard let project = workspace.projects, let selection = project.selection else { return }
                let editorSelection = codeReviewSelection(blocks, project: project, selection: selection)
                guard blocks.allSatisfy({ $0.pathHint != nil }) || editorSelection != nil else { return }
                reviewedCode = NativeReviewedCodeRequest(threadID: threadID, messageID: message.id,
                    blocks: blocks, destination: .local(project, selection, editorSelection)) {
                            originIsCurrent() && workspace.projects === project && project.selection == selection
                        }
            }
        } else {
            prepareRun = nil
            runSnippet = nil
            reviewChanges = nil
        }
        let localCitation = chats.localCitationPresentation(threadID: referenceThreadID, messageID: message.id)
        let memoryCitation = chat.memoryCitations[message.id] ?? localCitation.receipt
        let showsActions = message.role != .user || hoveredMessage == message.id ||
            focusedMessageCopy == message.id || focusedMessageActions == message.id
        return ChatMessageRow(isUser: message.role == .user) {
            if message.role == .assistant, let model = chat.answeringModel(for: message.id) {
                Text(model)
                    .font(.caption)
                    .foregroundStyle(Spectrum.secondary)
                    .accessibilityIdentifier("chat.reply.answeringModel")
            }
            if message.role == .assistant, let reasoning = message.reasoning {
                ChatThinkingView(reasoning: reasoning, expansion: thinkingExpansion(metadata?.executionID))
            }
            ChatMessageContentView(source: visibleContent, isStreaming: false,
                showMemoryCitations: message.role == .assistant, memoryCitation: memoryCitation,
                verifiesPastedCitations: message.role == .user,
                browserSources: metadata?.browserSources ?? [],
                onOpenProjectFile: message.role == .assistant ? { reference in
                    guard let threadID = referenceThreadID else { return }
                    workspace.openChatFileReference(reference, chat: chat, chatPaneID: paneID,
                        threadID: threadID, selectionGeneration: referenceGeneration)
                } : nil, onOpenWebLink: message.role == .assistant ? { url in
                    guard let threadID = referenceThreadID else { return }
                    workspace.openChatWebSource(url, chat: chat, chatPaneID: paneID,
                        threadID: threadID, selectionGeneration: referenceGeneration)
                } : nil, prepareRun: prepareRun, run: runSnippet, reviewCode: reviewChanges,
                canReviewUntargetedCode: canReviewUntargetedCode)
                .font(.system(size: proseSize))
                .chatMessageBubble(isUser: message.role == .user)
                .environment(\.skillDraftReviewer, message.role == .assistant
                    && NativeSkillDraftReviewer.allows(message.id, in: chat.transcriptItems) ? skillDraftReviewer : nil)
            if let attachments = message.localAttachments {
                VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
                    ForEach(attachments.indices, id: \.self) { index in
                        NativeSentAttachmentCard(attachment: attachments[index])
                    }
                }
                .accessibilityIdentifier("chat.sentAttachments")
            }
            if let presentation = message.hostedPresentation {
                if let status = presentation.status {
                    Label(status == .failed ? "Failed" : "Incomplete", systemImage: "exclamationmark.circle")
                        .font(.caption)
                        .foregroundStyle(Spectrum.warning)
                        .accessibilityIdentifier("chat.hostedMessageStatus")
                }
                if let attachments = presentation.attachments {
                    VStack(alignment: .leading, spacing: 3) {
                        Label("On your other device", systemImage: "paperclip")
                        ForEach(attachments.indices, id: \.self) { index in
                            Text("\(attachments[index].fileName) · \(attachments[index].size) bytes")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(Spectrum.secondary)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("chat.hostedAttachments")
                } else if presentation.attachmentDetailsUnavailable == true {
                    Label("Attachment (details unavailable)", systemImage: "paperclip")
                        .font(.caption)
                        .foregroundStyle(Spectrum.secondary)
                        .accessibilityIdentifier("chat.hostedAttachmentUnavailable")
                }
            }
            if (localCitation == .removed || localCitation == .notKept), memoryCitation == nil {
                Text(localCitation == .notKept ? "Citation not kept" : "Source record removed")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: Spectrum.Space.sm) {
                ChatCopyMessageButton(content: visibleContent, isIconOnly: true)
                    .focused($focusedMessageCopy, equals: message.id)
                if chats.usesFolderStorage, let threadID = referenceThreadID {
                    Button {
                        workspace.branchFromMessage(paneID: paneID, threadID: threadID,
                            selectionGeneration: referenceGeneration, messageID: message.id)
                    } label: {
                        Label("Branch from This Message", systemImage: "arrow.triangle.branch")
                            .labelStyle(.iconOnly)
                    }
                    .buttonStyle(ChatAnswerActionStyle())
                    .focusEffectDisabled()
                    .help("Branch from this message without sending")
                    .disabled(!workspace.canBranchFromMessage(paneID: paneID))
                }
                if message.role == .assistant, let threadID = referenceThreadID,
                   chat.offersRetry(replyID: message.id) {
                    Button {
                        chat.requestRetry(replyID: message.id, threadID: threadID,
                            generation: referenceGeneration)
                    } label: {
                        Label("Retry", systemImage: "arrow.clockwise")
                            .labelStyle(.iconOnly)
                    }
                    .buttonStyle(ChatAnswerActionStyle())
                    .focusEffectDisabled()
                    .help("Retry in this chat")
                    .disabled(workspace.isInputFrozen || !chat.canRetry(replyID: message.id))
                }
                if message.role == .user {
                    Menu {
                        Button(ChatBranchAccessibility.editAndBranch) {
                            beginEdit(messageID: message.id, chat: chat)
                        }
                        .disabled(workspace.isInputFrozen || !chats.canMutate ||
                            !chat.canEditAndBranch(messageID: message.id))
                    } label: {
                        Label(ChatBranchAccessibility.messageActions, systemImage: "ellipsis")
                            .labelStyle(.iconOnly)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .focused($focusedMessageActions, equals: message.id)
                    .accessibilityLabel(ChatBranchAccessibility.messageActions)
                    .help(ChatBranchAccessibility.messageActions)
                } else if let metadata {
                    ChatAssistantExecutionMetadataView(presentation: metadata, isPresented: Binding(
                        get: { showingAnswerDetails == message.id },
                        set: { showingAnswerDetails = $0 ? message.id : nil }
                    ))
                }
            }
            .font(.system(size: Spectrum.TypeSize.control))
            .foregroundStyle(Spectrum.tertiary)
            .opacity(showsActions ? 1 : 0.01)
            .animation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion), value: showsActions)
            .allowsHitTesting(showsActions)
        }
        .fusionMessageArrival(shouldAnimate: hasRecordedBaseline && baselineThreadID == chat.selectedThreadID && !baselineMessageIDs.contains(message.id))
        .onHover { isHovered in
            guard message.role == .user else { return }
            if isHovered { hoveredMessage = message.id }
            else if hoveredMessage == message.id { hoveredMessage = nil }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(message.role == .user ? "Your message" : "Fusion message")
        .contextMenu {
            if message.role == .user {
                Button(ChatBranchAccessibility.editAndBranch) {
                    beginEdit(messageID: message.id, chat: chat)
                }
                .disabled(
                    workspace.isInputFrozen ||
                    !chats.canMutate ||
                    !chat.canEditAndBranch(messageID: message.id)
                )
            }
        }
    }

    @ViewBuilder
    private func compactMutationResults(for itemID: NativeChatTranscriptItem.ID, chat: NativeChatPaneStore) -> some View {
        if case .execution(let executionID) = itemID {
            compactMutationResults(for: executionID, chat: chat)
        }
    }

    @ViewBuilder
    private func compactMutationResults(for executionID: String, chat: NativeChatPaneStore) -> some View {
        let threadID = chat.selectedThreadID
        let generation = chat.selectionGeneration
        let results = ChatToolMutationResultPresentation.results(for: executionID, in: chat.transcriptItems)
        if !results.isEmpty {
            VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
                ForEach(results) { result in
                    if let reference = result.reference,
                       workspace.toolMutationFileReference(for: result.record, chatPaneID: paneID) == reference {
                        Button {
                            guard let threadID else { return }
                            workspace.openToolMutationFile(reference, record: result.record, chat: chat,
                                chatPaneID: paneID, threadID: threadID, selectionGeneration: generation)
                        } label: {
                            Label(result.label, systemImage: ChatToolMutationResultPresentation.symbolName)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(Spectrum.workDisclosure)
                        .help("Open the current file in Editor. It may have changed since this reply.")
                        .accessibilityIdentifier("chat.verifiedFileResult")
                    } else {
                        Label(result.label, systemImage: ChatToolMutationResultPresentation.symbolName)
                            .foregroundStyle(Spectrum.body)
                            .accessibilityIdentifier("chat.verifiedFileResult")
                    }
                }
            }
            .font(.system(size: Spectrum.TypeSize.control, weight: .medium))
        }
    }

    private func codeReviewSelection(_ blocks: [ChatReviewedCodeBlock], project: ProjectWindowStore,
                                     selection: ProjectSelectionContext) -> NativeReviewedCodeRequest.Selection? {
        guard blocks.count == 1, let paneID = workspace.targetCodePaneID(),
              let buffer = project.editors.pane(paneID: paneID)?.selectedBuffer,
              let source = buffer.document.source, source.rootIdentity == selection.rootIdentity,
              source.grantID == selection.grantID, !buffer.document.isModified,
              buffer.document.baseline.bytes == Data(buffer.document.text.utf8),
              let range = Range(buffer.session.selectedRange, in: buffer.document.text), !range.isEmpty else {
            return nil
        }
        var replacement = buffer.document.text
        replacement.replaceSubrange(range, with: blocks[0].text)
        return .init(source: source, expected: buffer.document.baseline.bytes, replacement: replacement)
    }

    @ViewBuilder
    private func transcriptItemView(
        _ item: NativeChatTranscriptItem,
        chat: NativeChatPaneStore,
        checkpoints: [ChatCompactionMarker],
        commandOutputMessageID: UUID?,
        interruptedCommandOutputExecutionID: String?
    ) -> some View {
        switch item {
        case .message(let message, let metadata):
            messageView(message, chat: chat, metadata: metadata)
            if let executionID = metadata?.executionID {
                compactMutationResults(for: executionID, chat: chat)
            }
            let access = workspace.agentAccess(for: paneID)
            if workspace.chatProjectMatchesSelection(paneID: paneID),
               access.hasCommandOutput(for: workspace.projects?.selection),
               commandOutputMessageID == message.id,
               let output = access.lastCommandOutput {
                ChatCommandOutputCard(output: output, status: access.lastCommandStatus ?? .resultUnverified,
                    cleanupPending: chat.runtimeCleanupPresentation != nil &&
                        chat.displayedWorkspacePublication?.chatOutputOwner == access.commandOutputOwner,
                    command: access.lastCommand, verifiedChangeSummary: access.lastVerifiedChangeSummary)
                    .id(access.lastCommandOutputID)
            }
            ForEach(checkpoints.filter { $0.throughMessageID == message.id }) { checkpoint in
                compactionMarker(checkpoint)
            }
            if let review = chat.fileAssistance?.reviewPresentation, review.messageID == message.id {
                NativeFileProposalReviewView(proposal: review,
                    isEnabled: !workspace.isInputFrozen && !workspace.hasPendingConfirmation && !chat.isRunning,
                    apply: { workspace.applyFileProposal(chatPaneID: paneID, reviewID: review.id) },
                    discard: { chat.fileAssistance?.invalidate() })
            } else if let result = chat.fileAssistance?.lastApplication, result.messageID == message.id {
                Label(result.text, systemImage: "checkmark.circle")
                    .font(.caption).foregroundStyle(.secondary)
            } else if message.fileAssistance != nil {
                Label("This file review is no longer active. Select the file and ask again for a new proposal.", systemImage: "doc.badge.clock")
                    .font(.caption).foregroundStyle(.secondary)
            }
        case .toolHistory(_, let rows):
            let threadID = chat.selectedThreadID
            let generation = chat.selectionGeneration
            ChatToolHistoryView(rows: rows, sourceLocations: { record in
                workspace.toolSourceLocations(for: record, chatPaneID: paneID)
            }, openSource: { record, location in
                guard let threadID else { return }
                workspace.openToolSourceLocation(location, record: record, chat: chat,
                    chatPaneID: paneID, threadID: threadID, selectionGeneration: generation)
            }, mutationFileReference: { record in
                workspace.toolMutationFileReference(for: record, chatPaneID: paneID)
            }, openMutationFile: { record, reference in
                guard let threadID else { return }
                workspace.openToolMutationFile(reference, record: record, chat: chat,
                    chatPaneID: paneID, threadID: threadID, selectionGeneration: generation)
            })
            if let threadID, let selection = workspace.chatAgentProject(for: paneID)?.selection {
                ForEach(rows.filter {
                    ($0.record.toolName == "trashPath" || $0.record.toolName == "runCommand") &&
                    ($0.record.outcome != nil || $0.executionStatus != .running)
                }) { row in
                    ChatDeletionUndoView(workspace: workspace, chat: chat, paneID: paneID,
                        threadID: threadID, generation: generation, selection: selection, record: row.record)
                }
                .id(generation)
            }
        case .skills(_, let uses):
            NativeSkillUseLine(uses: uses)
        case .previousAttempts(_, let attempts):
            ChatPreviousAttemptsView(attempts: attempts)
        case .terminal(let execID, let presentation):
            ChatTerminalExecutionStatusView(
                presentation: presentation,
                detailOverride: chat.contextLimitErrorByExecutionID[execID],
                retry: { requestWorkspaceChatRetry(workspace: workspace, paneID: paneID, chat: chat) },
                retryIsEnabled: !workspace.isInputFrozen && chats.canMutate && chat.canRetryLastResponse,
                openModelLimits: {
                    settingsTab = .models
                    openWindow(id: FusionSettingsView.windowID)
                }
            )
            compactMutationResults(for: item.id, chat: chat)
        case .unfinished(_, let presentation):
            ChatUnfinishedResponseView(presentation: presentation, retry: { requestWorkspaceChatRetry(workspace: workspace, paneID: paneID, chat: chat) },
                retryIsEnabled: !workspace.isInputFrozen && chats.canMutate && chat.canRetryLastResponse,
                continueResponse: {
                    guard !workspace.isInputFrozen, workspace.isPaneVisible(paneID),
                          workspace.chatStore(for: paneID) === chat,
                          workspace.layout.focusedPaneID == paneID else { return }
                    _ = chat.continueInterruptedResponse()
                },
                continueIsEnabled: !workspace.isInputFrozen && chats.canMutate && chat.canContinueInterruptedResponse)
            compactMutationResults(for: item.id, chat: chat)
        }
        let access = workspace.agentAccess(for: paneID)
        if let executionID = interruptedCommandOutputExecutionID,
           item.id == .execution(executionID),
           workspace.chatProjectMatchesSelection(paneID: paneID),
           access.hasCommandOutput(for: workspace.projects?.selection),
           let output = access.lastCommandOutput {
            ChatCommandOutputCard(output: output, status: access.lastCommandStatus ?? .resultUnverified,
                cleanupPending: chat.runtimeCleanupPresentation != nil &&
                    chat.displayedWorkspacePublication?.chatOutputOwner == access.commandOutputOwner,
                command: access.lastCommand, verifiedChangeSummary: access.lastVerifiedChangeSummary)
                .id(access.lastCommandOutputID)
        }
    }

    private func compactionMarker(_ checkpoint: ChatCompactionMarker) -> some View {
        DisclosureGroup("Earlier messages summarized") {
            Text(checkpoint.summary)
                .textSelection(.enabled)
                .padding(.top, Spectrum.Space.xs)
        }
        .font(.caption)
        .foregroundStyle(Spectrum.secondary)
        .accessibilityIdentifier("chat.compactionMarker")
    }

    private func streamingExecutionID(_ chat: NativeChatPaneStore) -> String? {
        switch chat.presentationState {
        case .running(let id), .cancelling(let id): id
        default: nil
        }
    }

    private func streamingBrowserSources(_ chat: NativeChatPaneStore,
                                         executionID: String?) -> [ChatMarkdownDocument.Source] {
        guard let executionID else { return [] }
        for item in chat.transcriptItems.reversed() {
            if case .toolHistory(let id, let rows) = item, id == executionID {
                return ChatAssistantExecutionPresentation.observedBrowserSources(executionID: id, records: rows.map(\.record))
            }
        }
        return []
    }

    private func thinkingExpansion(_ executionID: String?) -> Binding<Bool?>? {
        guard let executionID else { return nil }
        return Binding(
            get: { thinkingExpansionByExecution[executionID] },
            set: { thinkingExpansionByExecution[executionID] = $0 }
        )
    }

    @ViewBuilder
    private func unassignedChatScope(_ chat: NativeChatPaneStore) -> some View {
        if let threadID = chat.selectedThreadID, workspace.associatedProject(for: paneID) == nil {
            let selectionGeneration = chat.selectionGeneration
            HStack(spacing: Spectrum.Space.sm) {
                Text("No project")
                    .foregroundStyle(Spectrum.subtleText)
                    .accessibilityIdentifier("chat.projectScope")
                Button("Open a Project") {
                    workspace.openProjectForAgent(from: chat, threadID: threadID,
                        selectionGeneration: selectionGeneration)
                }
                .buttonStyle(.borderless)
                .disabled(!workspace.canOpenProject(from: chat, allowReopen: true))
                .accessibilityIdentifier("chat.chooseProjectFolder")
            }
            .font(.system(size: Spectrum.TypeSize.small))
        }
    }

    @ViewBuilder
    private func composerAccessControl(_ chat: NativeChatPaneStore, presentation: NativeChatProjectToolPresentation = .local) -> some View {
        let selectedMode = workspace.chatApprovalMode(for: paneID)
        let access = workspace.agentAccess(for: paneID)
        let owner = workspace.chatAgentProject(for: paneID)
        let project = workspace.associatedProject(for: paneID)
        let matches = owner != nil || project == nil
        let enabled = owner?.phase == .idle && access.isEnabled(for: owner?.selection)
        let effectiveMode = workspace.effectiveProjectApprovalMode(for: chat)
        let mode = effectiveMode ?? selectedMode
        let loss = workspace.lostChatProjectAccess(for: chat)
        let preparing = workspace.isPreparingChatProjectAccess(paneID: paneID)
        let hasFileContext = chat.fileAssistance?.contextPresentation != nil
        let fullAccessUnavailable = selectedMode == .fullAccess &&
            (!enabled || mode != .fullAccess || !access.allowsEditing ||
             (presentation.offersCommandPermissions && !access.allowsCommands))
        let threadID = chat.selectedThreadID
        let selectionGeneration = chat.selectionGeneration
        // An unassigned chat can have an explicitly approved folder for tools.
        // Show that folder in this permissions control when the grant is active.
        let projectName = project?.displayName ?? (enabled || threadID == nil ? owner?.selection?.displayName : nil)
        let label = ChatProjectAccessPresentation(projectName: projectName,
            matches: matches, enabled: enabled, preparing: preparing,
            hasFileContext: hasFileContext,
            effectiveAccessLabel: presentation.accessLabel(allowsEditing: access.allowsEditing,
                allowsCommands: access.allowsCommands, approvalMode: access.approvalMode),
            fullAccessUnavailable: loss == nil && fullAccessUnavailable && !access.requiresApprovalForSession,
            folderUnavailable: loss != nil)
        let effectiveAccessTitle: String? = loss != nil ? "Folder unavailable"
            : hasFileContext ? label.title
            : projectName == nil ? "No project access"
            : !enabled || effectiveMode == nil ? "Project permissions" : nil
        VStack(alignment: .leading, spacing: 4) {
            Button {
                showsApprovalPicker.toggle()
            } label: {
                ChatComposerAccessButtonLabel(mode: mode,
                    connectedProjectName: enabled ? projectName : nil,
                    warnsAboutAutomaticEdits: chat.fileAssistance?.contextPresentation == nil &&
                        presentation.warnsAboutAutomaticEdits(enabled: enabled, allowsEditing: access.allowsEditing,
                            approvalMode: access.requiresApprovalForSession ? .askForApproval : access.approvalMode),
                    effectiveAccessTitle: effectiveAccessTitle)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Project permissions")
            .accessibilityIdentifier("chat.projectPermissions")
            .accessibilityValue("\(effectiveAccessTitle ?? mode.title) · \(label.detail)")
            .help(label.detail)
            .popover(isPresented: $showsApprovalPicker, arrowEdge: .top) {
                ChatComposerAccessPopover(mode: effectiveMode,
                    modesEnabled: threadID != nil && !workspace.isInputFrozen,
                    projectName: projectName,
                    onSelect: { next in
                        guard threadID != nil, !workspace.isInputFrozen else { return }
                        showsApprovalPicker = false
                        workspace.chooseChatApprovalMode(next, paneID: paneID, threadID: threadID,
                                                         selectionGeneration: selectionGeneration)
                    }) {
                    if workspace.projects != nil {
                        Button("Change Project…", systemImage: "folder.badge.plus") {
                            showsApprovalPicker = false
                            workspace.openProjectForAgent(from: chat, threadID: threadID,
                                selectionGeneration: selectionGeneration)
                        }
                        .disabled(threadID == nil || !workspace.canOpenProject(from: chat, allowReopen: true))
                        .accessibilityIdentifier("chat.openProjectFolder")
                    }
                    if projectName != nil {
                        Button("Disconnect") {
                            showsApprovalPicker = false
                            workspace.disconnectAgentAccess(paneID: paneID, threadID: threadID,
                                selectionGeneration: selectionGeneration)
                        }
                        .accessibilityIdentifier("chat.disconnectProjectAccess")
                    }
                }
            }
            .onChange(of: selectionGeneration) { _, _ in showsApprovalPicker = false }
            // Explanations remain inspectable; each action has its own admission checks.
            if loss == nil, let notice = label.notice {
                Text(notice).foregroundStyle(.secondary)
            }
            if let reason = label.fullAccessRecoveryReason {
                Text(reason).foregroundStyle(Spectrum.warning)
                    .accessibilityIdentifier("chat.fullAccessUnavailable")
            }
        }
        .font(.caption)
        if let error = workspace.agentAccessError(for: paneID) {
            Text(error).font(.caption).foregroundStyle(Spectrum.warning)
        }
        if access.isApplying, access.lastCommandStatus == .resultUnverified,
           let reason = access.nativeQuitRefusalReason {
            Text(reason).font(.caption).foregroundStyle(Spectrum.warning)
        }
    }

    @ViewBuilder
    private func projectChatContextControls(_ chat: NativeChatPaneStore) -> some View {
        let items = chat.projectChatContext.items
        if let selection = chat.projectChatContext.selection, selection == workspace.projects?.selection, !items.isEmpty {
            let target = workspace.projectChatContextTarget(for: chat)
            DisclosureGroup(isExpanded: $showsProjectChatContext) {
                VStack(alignment: .leading, spacing: 5) {
                    ScrollView {
                        VStack(spacing: 2) {
                            ForEach(items) { item in
                                HStack(spacing: 8) {
                                    ProjectFileOriginLabel(.thisMac)
                                    Text(item.label).lineLimit(1).truncationMode(.middle)
                                        .help(item.label)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    Button("Remove \(item.label)", systemImage: "xmark.circle.fill") {
                                        projectChatContextIssue = workspace.changeProjectChatContext({ current in
                                            current.removeProjectChatContext(item)
                                            return nil
                                        }, selection: selection, target: target)
                                    }
                                    .buttonStyle(.borderless).labelStyle(.iconOnly).disabled(target == nil)
                                }
                                .frame(minHeight: 20)
                            }
                        }
                    }
                    .frame(height: min(CGFloat(items.count) * 22, 108))
                    if let projectChatContextIssue {
                        Text(projectChatContextIssue).foregroundStyle(Spectrum.warning)
                    }
                    Button("Insert References into Prompt") {
                        projectChatContextIssue = workspace.insertProjectChatContextInPrompt(selection: selection, target: target)
                    }
                    .disabled(target == nil)
                    .help("Insert relative paths and source locations into the draft")
                    .accessibilityIdentifier("chat.projectContext.insert")
                }
                .padding(.vertical, 4)
            } label: {
                Label("Project context · \(items.count)", systemImage: "doc.on.doc")
                    .accessibilityLabel("Project context, \(items.count) of \(NativeProjectChatContext.maximumItems) references")
            }
            .font(.caption)
            .accessibilityIdentifier("chat.projectContext")
            .onChange(of: selection) { _, _ in projectChatContextIssue = nil }
        }
    }

    private func fileAssistanceStatusCard(_ context: NativeFileAssistanceStore.ContextPresentation) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: context.mode == .create ? "doc.badge.plus" : "doc.text")
            VStack(alignment: .leading, spacing: 3) {
                Text(context.mode == .create ? "New file · unsaved draft" : context.displayName)
                    .lineLimit(1)
                Text(context.mode == .create ? "Ask the model for one new draft."
                    : "Sending shares this captured file text (\(context.textByteCount) bytes) with the model.")
                    .foregroundStyle(.secondary)
                Text("Single-file proposal mode · project tools paused until this context is removed.")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.caption).padding(9)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
    }

    @ViewBuilder
    private func fileAssistanceError(_ chat: NativeChatPaneStore) -> some View {
        if let error = chat.fileAssistance?.errorMessage {
            NativeDismissibleNoticeStrip(identity: "fileAssistance:\(error)") {
            Label(error, systemImage: "exclamationmark.triangle")
                .font(.caption).foregroundStyle(Spectrum.warning)
            }
        }
    }

#if FUSION_VISUAL_QA_PROFILE
    private func createSourceInspectionFixture(_ chat: NativeChatPaneStore) {
        guard !sourceInspectionFixtureIsSaving, !workspace.isInputFrozen, !chat.isRunning,
              workspace.chatStore(for: paneID) === chat else { return }
        if let result = sourceInspectionFixtureResult {
            chat.select(threadID: result.threadID)
            return
        }
        sourceInspectionFixtureIsSaving = true
        sourceInspectionFixtureError = nil
        Task { @MainActor in
            defer { sourceInspectionFixtureIsSaving = false }
            do {
                let result = try await NativeQASourceInspectionFixture.create(in: chats)
                sourceInspectionFixtureResult = result
                guard workspace.chatStore(for: paneID) === chat, !workspace.isInputFrozen else { return }
                chat.select(threadID: result.threadID)
            } catch {
                sourceInspectionFixtureError = (error as? LocalizedError)?.errorDescription ?? "Could not save the fixture."
            }
        }
    }
#endif

    private func beginEdit(messageID: UUID, chat: NativeChatPaneStore) {
        guard !workspace.isInputFrozen, workspace.isPaneVisible(paneID),
              workspace.chatStore(for: paneID) === chat else { return }
        // The message menu has its own focus state. Adopt its actual pane before
        // presenting a sheet so compact geometry keeps the review owner visible.
        workspace.recordKeyboardFocus(paneID)
        guard workspace.layout.focusedPaneID == paneID else { return }
        if let threadID = chat.selectedThreadID, chats.hasEarlierArchivedHistory(threadID: threadID) {
            guard let capture = chat.requestArchivedEditConfirmation(messageID: messageID) else { return }
            Task { @MainActor in
                guard let confirmation = await capture.value else { return }
                guard !workspace.isInputFrozen, workspace.isPaneVisible(paneID),
                      workspace.chatStore(for: paneID) === chat,
                      workspace.layout.focusedPaneID == paneID,
                      chat.selectedThreadID == threadID,
                      chat.selectionGeneration == confirmation.selectionGeneration,
                      chats.thread(id: threadID)?.revision == confirmation.sourceThreadRevision,
                      chat.canEditAndBranch(messageID: messageID) else {
                    chat.cancelBranchConfirmation(confirmation)
                    return
                }
                presentEdit(confirmation, chat: chat)
            }
            return
        }
        guard let confirmation = chat.makeEditConfirmation(messageID: messageID) else { return }
        presentEdit(confirmation, chat: chat)
    }

    private func presentEdit(_ confirmation: NativeChatPaneBranchConfirmation, chat: NativeChatPaneStore) {
        if let displaced = branchPresentation.presentEdit(confirmation) {
            chat.cancelBranchConfirmation(displaced)
        }
    }

    private func cancelEdit(sessionID: UUID, chat: NativeChatPaneStore) {
        guard let confirmation = branchPresentation.cancelEdit(sessionID: sessionID) else { return }
        chat.cancelBranchConfirmation(confirmation)
    }

    private func confirmEdit(sessionID: UUID, chat: NativeChatPaneStore) {
        guard !workspace.isInputFrozen,
              let session = branchPresentation.editSession,
              session.id == sessionID,
              chat.canEditAndBranch(messageID: session.targetMessageID),
              let submission = branchPresentation.takeSubmission(sessionID: sessionID) else { return }
        if !chat.confirmReviewedEdit(submission.confirmation, editedPrompt: submission.editedPrompt) {
            chat.cancelBranchConfirmation(submission.confirmation)
        }
    }

    private func invalidateEditIfNotOwned(_ chat: NativeChatPaneStore, threadID: UUID?) {
        chat.cancelPendingArchiveBranchCapture()
        guard let confirmation = branchPresentation.invalidateIfNotOwned(
            paneID: paneID,
            threadID: threadID
        ) else { return }
        chat.cancelBranchConfirmation(confirmation)
    }

    private func invalidateEdit(_ chat: NativeChatPaneStore) {
        chat.cancelPendingArchiveBranchCapture()
        guard let confirmation = branchPresentation.invalidate() else { return }
        chat.cancelBranchConfirmation(confirmation)
    }

    private func editPresentationDidDisappear(sessionID: UUID, chat: NativeChatPaneStore) {
        let dismissal = branchPresentation.presentationDidDisappear(sessionID: sessionID)
        if let confirmation = dismissal.confirmation { chat.cancelBranchConfirmation(confirmation) }
        guard let messageID = dismissal.focusMessageID else { return }
        let selection = chat.selectionGeneration
        let threadID = chat.selectedThreadID
        DispatchQueue.main.async {
            guard workspace.isPaneVisible(paneID), !workspace.isClosed,
                  workspace.chatStore(for: paneID) === chat,
                  chat.selectionGeneration == selection, chat.selectedThreadID == threadID,
                  branchPresentation.editSession == nil else { return }
            focusedMessageActions = messageID
        }
    }

    private func editSession(
        sessionID: UUID?,
        chat: NativeChatPaneStore
    ) -> Binding<ChatEditBranchSession?> {
        Binding(
            get: {
                guard let sessionID, branchPresentation.editSession?.id == sessionID else { return nil }
                return branchPresentation.editSession
            },
            set: { next in
                guard next == nil, let sessionID else { return }
                // This closure captures the ID used to create this exact sheet.
                // A late nil writeback from replaced session A cannot target B.
                editPresentationDidDisappear(sessionID: sessionID, chat: chat)
            }
        )
    }

    private func editedPrompt(sessionID: UUID) -> Binding<String> {
        Binding(
            get: {
                guard branchPresentation.editSession?.id == sessionID else { return "" }
                return branchPresentation.editSession?.editedPrompt ?? ""
            },
            set: { branchPresentation.updateEditedPrompt($0, sessionID: sessionID) }
        )
    }

    private func durableTranscriptSignal(_ chat: NativeChatPaneStore) -> ChatTranscriptScrollSignal {
        ChatTranscriptScrollSignal(transcriptRevision: chat.transcriptRevision,
            streamingRevision: 0, hasError: chat.errorMessage != nil)
    }

    private func transcriptSignal(_ chat: NativeChatPaneStore) -> ChatTranscriptScrollSignal {
        ChatTranscriptScrollSignal(transcriptRevision: chat.transcriptRevision,
            streamingRevision: chat.streamingMessage.revision, hasError: chat.errorMessage != nil)
    }

    private func observeTranscriptGeometry(_ chat: NativeChatPaneStore, proxy: ScrollViewProxy) {
        guard let transcriptBottomPosition = transcriptScroll.bottomPosition,
              let transcriptViewportHeight = transcriptScroll.viewportHeight else { return }
        let signal = transcriptSignal(chat)
        let request = transcriptScroll.update {
            $0.observeGeometry(bottomPosition: transcriptBottomPosition,
                viewportHeight: transcriptViewportHeight, signal: signal)
        }
        if let request { requestLatestScroll(proxy, chat: chat, request: request) }
    }

    private func requestLatestScroll(
        _ proxy: ScrollViewProxy,
        chat: NativeChatPaneStore,
        request: ChatTranscriptFollowController.ScrollRequest,
        immediate: Bool = false
    ) {
        // Initial content and geometry callbacks may precede the identity
        // observer. Admit the current pane before binding so a delayed callback
        // from a retired pane cannot replace the new owner's pending scroll.
        guard workspace.chatStore(for: paneID) === chat else { return }
        let identity = ObjectIdentifier(chat)
        let selectionGeneration = chat.selectionGeneration
        let selectedThreadID = chat.selectedThreadID
        latestScrollScheduler.bind(to: identity)
        latestScrollScheduler.schedule(for: identity, immediate: immediate) {
            guard workspace.chatStore(for: paneID) === chat,
                  chat.selectionGeneration == selectionGeneration,
                  chat.selectedThreadID == selectedThreadID else { return }
            guard transcriptScroll.update({ $0.consume(request) }) else { return }
            proxy.scrollTo(latestAnchor, anchor: .bottom)
        }
    }

    private func admitUserScroll() {
        latestScrollScheduler.cancel()
        let bottom = transcriptScroll.bottomPosition ?? 0
        let height = transcriptScroll.viewportHeight ?? 0
        transcriptScroll.update { $0.beginUserScroll(bottomPosition: bottom, viewportHeight: height) }
    }

    private func settleUserScroll() {
        transcriptScroll.update { $0.endUserScroll() }
    }

    private var isTranscriptNearLatest: Bool {
        guard let transcriptBottomPosition = transcriptScroll.bottomPosition,
              let transcriptViewportHeight = transcriptScroll.viewportHeight else { return false }
        return ChatTranscriptFollowPolicy.isNearLatest(
            bottomPosition: transcriptBottomPosition,
            viewportHeight: transcriptViewportHeight
        )
    }

    private func draft(_ chat: NativeChatPaneStore) -> Binding<String> {
        Binding(
            get: { chat.draft },
            set: { chat.draft = $0 }
        )
    }

    private func blockedVendorPresentation(for provider: NativeLocalProviderKind) -> NativeVendorStatusPresentation? {
        guard let vendor = NativeVendorStatusPresentation.vendor(for: provider) else { return nil }
        let status: NativeVendorProgramStatus?
        switch vendor {
        case .codex: status = vendorPrograms.codexStatus
        case .claude: status = vendorPrograms.claudeStatus
        }
        guard let status else { return nil }
        let presentation = NativeVendorStatusPresentation(vendor: vendor, status: status)
        return presentation.chatBannerText == nil ? nil : presentation
    }

    private func modelSelectionKey(_ chat: NativeChatPaneStore) -> NativeChatModelSelectionKey? {
        chat.selectedThreadID.map { .init(ownerID: chats.ownerID, threadID: $0) }
    }

    private func selectedCodexAdmissionID(for key: NativeChatModelSelectionKey?) -> String? {
        switch chatModels.effectiveCodexConnection(for: key) {
        case .managedCodex: chatGPT == nil ? codex.chatAdmissionID : nil
        case .chatGPTRegistration(let id): chatGPT?.connection(for: id)?.chatAdmissionID
        case nil: nil
        }
    }

    @ViewBuilder
    private func awayRoutePrompt(_ chat: NativeChatPaneStore) -> some View {
        let key = modelSelectionKey(chat)
        let kind = chatModels.provider(for: key)
        NativeAwayRoutePrompt(kind: kind,
            routeAvailable: chatModels.routeAvailable(for: key, local: modelConnections),
            connections: modelConnections)
    }

    struct NativeAwayRoutePrompt: View {
        let kind: NativeLocalProviderKind
        let routeAvailable: Bool
        let connections: NativeModelConnectionStore

        var body: some View {
            if !kind.isSubscription, !connections.homeNetworks.isEmpty,
               routeAvailable, connections.awayDecision(for: kind).route == .ask {
                VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
                    Text("You’re away from home. Use Tailscale for \(kind.displayName)?")
                        .font(.caption)
                    HStack(spacing: Spectrum.Space.sm) {
                        Button("Use Tailscale") { connections.answerAwayPrompt(for: kind, consent: .useTailscale) }
                            .accessibilityIdentifier("chat.away.useTailscale")
                        Button("Not now") { connections.answerAwayPrompt(for: kind, consent: .notNow) }
                            .accessibilityIdentifier("chat.away.notNow")
                    }
                    .buttonStyle(.bordered)
                }
                .foregroundStyle(Spectrum.secondary)
                .accessibilityIdentifier("chat.away.prompt")
            }
        }
    }

    @ViewBuilder
    private func runtimeCleanupStatus(_ cleanup: NativeChatRuntimeCleanupPresentation, modelProblem: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(cleanup.headline, systemImage: cleanup.systemImage)
                .font(.caption.weight(.semibold))
                .foregroundStyle(cleanup.state == .ownershipUnknown ? Spectrum.warning : Spectrum.secondary)
            Text(cleanup.detail)
                .font(.caption)
                .foregroundStyle(Spectrum.secondary)
                .textSelection(.enabled)
            if let modelProblem {
                Text(modelProblem).font(.caption).foregroundStyle(Spectrum.warning)
                    .accessibilityIdentifier("chat.codexProjectModelProblem")
            }
            if let activity = cleanup.lastToolActivity {
                Label("Latest agent action: \(activity)", systemImage: "wrench.and.screwdriver")
                    .font(.caption)
                    .foregroundStyle(Spectrum.secondary)
                    .textSelection(.enabled)
            }
        }
        .padding(10)
        .background(Spectrum.raised)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .accessibilityIdentifier("chat.runtimeCleanupStatus")
        .accessibilityLabel([cleanup.headline, cleanup.detail, modelProblem].compactMap { $0 }.joined(separator: ". "))
    }

    private func primaryAction(_ chat: NativeChatPaneStore) -> some View {
        ChatComposerPrimaryAction(isRunning: chat.isRunning && !chat.canQueueSendAfterCleanup,
            canContinue: chat.canContinueInterruptedResponse, draftIsEmpty: chat.draft.isEmpty,
            canSend: workspace.canActivateChatSend(from: paneID),
            continueIsEnabled: !workspace.isInputFrozen && chats.canMutate,
            unavailableReason: workspace.chatSendUnavailableReason(from: paneID)
                ?? chat.runtimeCleanupPresentation?.detail
                ?? workspace.codexProjectModelProblem(paneID: paneID)
                ?? blockedVendorPresentation(for: chatModels.provider(for: modelSelectionKey(chat)))?.chatBannerText
                ?? workspace.subscriptionAttachmentNotice(paneID: paneID, chat: chat)
                ?? (chat.modelUsageLimitReached ? "Monthly model limit reached. Open Usage in Settings." : nil)
                ?? (chats.folderThreadNearCapacity(chat.selectedThreadID)
                    ? "This chat is nearing 100,000 messages. Start another chat to keep sending." : nil),
            stop: { workspace.stopChat(chat) },
            continueResponse: { _ = chat.continueInterruptedResponse() },
            send: { send(chat) })
#if DEBUG && !FUSION_RELEASE_BUILD
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                Self.primaryActionFrameDidChange?(paneID, $0)
            }
#endif
    }

    private func compactionControls(_ chat: NativeChatPaneStore, canCompact: Bool) -> some View {
        HStack(spacing: Spectrum.Space.xs) {
            if chat.compactionStatus == .compacting {
                ProgressView().controlSize(.small)
                Text("Compacting…")
                    .accessibilityIdentifier("chat.compaction.working")
            } else {
                if case .compacted(let count)? = chat.compactionStatus {
                    Text("Compacted — \(count) messages summarised")
                        .accessibilityIdentifier("chat.compaction.complete")
                }
                if canCompact {
                Spacer(minLength: Spectrum.Space.xs)
                Button(chat.hasComposerInput ? "Compact and send" : "Compact") {
                    guard workspace.isPaneVisible(paneID), workspace.chatStore(for: paneID) === chat,
                          workspace.canUseChatLibrary, !workspace.hasPendingConfirmation, !workspace.isStoppingAgentRuns,
                          !chat.hasComposerInput || workspace.canSubmitChat(from: paneID) else { return }
                    let project = workspace.projects
                    let selection = project?.selection
                    _ = chat.compactAndContinue {
                        guard workspace.projects === project, workspace.projects?.selection == selection else { return }
                        send(chat)
                    }
                }
                .buttonStyle(.fusionProminent)
                .disabled(chat.isRunning || !chat.folderThreadIsHydrated || !chats.canMutate ||
                    !workspace.canUseChatLibrary || workspace.hasPendingConfirmation || workspace.isStoppingAgentRuns ||
                    (chat.hasComposerInput && !workspace.canSubmitChat(from: paneID)))
                .accessibilityIdentifier("chat.composer.compact")
                }
            }
        }
        .font(.caption)
        .foregroundStyle(Spectrum.secondary)
    }

    private func send(_ chat: NativeChatPaneStore) {
        workspace.activateChatSend(from: paneID, expectedChat: chat)
    }
}

enum ChatCompactionEligibility {
    /// A rolling checkpoint can precede the mounted message page in a long chat.
    static func checkpointInLoadedTail(_ id: UUID?, coveredMessages: Int?, totalMessages: Int?,
                                       loadedMessages: Int) -> UUID? {
        if let coveredMessages, let totalMessages, coveredMessages <= totalMessages - loadedMessages {
            return nil
        }
        return id
    }

    static func canOfferManualCompact(thread: NativeChatThreadRecord?, checkpointMessageID: UUID?,
                                      provider: NativeLocalProviderKind, historyTokens: Int?, capacity: Int?,
                                      historyRequiresPreparation: Bool = false) -> Bool {
        guard !provider.isSubscription else { return false }
        return hasContent(thread: thread, checkpointMessageID: checkpointMessageID) &&
            reachedManualThreshold(provider: provider, historyTokens: historyTokens, capacity: capacity,
                historyRequiresPreparation: historyRequiresPreparation)
    }

    /// The latest invalid tool call can still contribute uncovered history
    /// when context preparation is needed.
    static func hasLatestInvalidToolFailure(thread: NativeChatThreadRecord?, checkpointMessageID: UUID?) -> Bool {
        guard let thread, let latest = thread.executions.last, latest.status == .error,
              latest.failureCode == .toolArgumentsInvalid || latest.failureCode == .toolInvalidStreak,
              let promptIndex = thread.messages.firstIndex(where: { $0.id == latest.userMessageID && $0.role == .user })
        else { return false }
        guard let checkpointMessageID else { return true }
        guard let checkpointIndex = thread.messages.firstIndex(where: { $0.id == checkpointMessageID }) else {
            return false
        }
        return promptIndex > checkpointIndex
    }

    static func reachedManualThreshold(provider: NativeLocalProviderKind, historyTokens: Int?, capacity: Int?,
                                       historyRequiresPreparation: Bool = false) -> Bool {
        guard !provider.isSubscription, let capacity, capacity > 0 else { return false }
        if historyRequiresPreparation { return true }
        guard let historyTokens else { return false }
        return Double(historyTokens) / Double(capacity) >= 0.60
    }

    static func hasContent(thread: NativeChatThreadRecord?, checkpointMessageID: UUID?) -> Bool {
        guard let thread else { return false }
        let start: Int
        if let checkpointMessageID {
            guard let index = thread.messages.firstIndex(where: { $0.id == checkpointMessageID }) else { return false }
            start = index + 1
        } else {
            start = 0
        }
        let tail = thread.messages.dropFirst(start)
        if tail.contains(where: { $0.role == .assistant }) { return true }
        if let records = thread.toolHistory?.records, !records.isEmpty {
            let messageIDs = Set(tail.map(\.id))
            let executionIDs = Set(thread.executions.lazy.filter {
                $0.status != .running && messageIDs.contains($0.userMessageID)
            }.map(\.executionID))
            if records.contains(where: { $0.outcome != nil && executionIDs.contains($0.executionID) }) {
                return true
            }
        }
        return hasLatestInvalidToolFailure(thread: thread, checkpointMessageID: checkpointMessageID)
    }
}

struct ChatComposerContextControl: View {
    let remaining: ChatContextRemainingPresentation?
    var usage: ChatCodexContextUsagePresentation? = nil
    let showDetails: () -> Void

    private var summary: String {
        remaining?.label ?? usage?.label ?? "Chat context and capabilities"
    }

    var body: some View {
        Button(action: showDetails) {
            Group {
                if let remaining {
                    let color = remaining.pressure == .critical ? Spectrum.danger
                        : remaining.pressure == .warning ? Spectrum.warning : Spectrum.secondary
                    ZStack {
                        Circle().strokeBorder(Spectrum.tertiary.opacity(0.35), lineWidth: 1.5)
                        Circle()
                            .trim(from: 0, to: remaining.fractionUsed)
                            .stroke(color, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                            .padding(0.75)
                    }
                    .frame(width: 15, height: 15)
                } else {
                    Image(systemName: "info.circle")
                }
            }
            .frame(width: Spectrum.Metric.control, height: Spectrum.Metric.control)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Spectrum.tertiary)
        .accessibilityIdentifier(remaining == nil ? "chat.contextDetails" : "chat.contextRemaining")
        .accessibilityLabel(summary)
        .accessibilityHint("Shows chat context details")
        .help(summary)
    }
}

private struct NativeSentAttachmentCard: View {
    let attachment: NativeChatLocalAttachment

    private var label: some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(attachment.name).lineLimit(1)
                Text("\(attachment.byteCount.formatted()) bytes · \(attachment.mediaType.hasPrefix("image/") ? "image" : "context file")")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        } icon: {
            Image(systemName: attachment.mediaType.hasPrefix("image/") ? "photo" : "doc")
        }
    }

    var body: some View {
        Group {
            if let bytes = attachment.previewImage {
                DisclosureGroup {
                    if let image = NSImage(data: bytes) {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: 440, maxHeight: 360)
                            .accessibilityLabel("\(attachment.name) preview")
                    } else {
                        Text("Preview unavailable")
                            .foregroundStyle(.secondary)
                    }
                } label: { label }
            } else {
                label
            }
        }
        .padding(8)
        .frame(maxWidth: 460, alignment: .leading)
        .background(Spectrum.raised, in: RoundedRectangle(cornerRadius: Spectrum.Radius.md))
        .accessibilityIdentifier("chat.sentAttachmentCard")
    }
}

struct ChatMessageRow<Content: View>: View {
    let isUser: Bool
    @ViewBuilder let content: Content

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            if isUser {
                Spacer(minLength: 0)
                    .containerRelativeFrame(.horizontal) { width, _ in
                        min(Spectrum.Metric.threadWidth, max(0, width - 32)) * 0.3
                    }
            }
            VStack(alignment: isUser ? .trailing : .leading, spacing: Spectrum.Space.sm) {
                content
            }
        }
    }
}

extension View {
    func chatMessageBubble(isUser: Bool) -> some View {
        padding(.horizontal, isUser ? Spectrum.Space.lg : 0)
            .padding(.vertical, isUser ? 10 : 0)
            .background(isUser ? Spectrum.raised : Color.clear,
                        in: RoundedRectangle(cornerRadius: Spectrum.Radius.xxl))
    }
}

struct ChatComposerEditor<ConfiguredEditor: View>: View {
    let text: Binding<String>
    let font: Font
    let placeholder: String
    let placeholderFont: Font
    let configure: (TextEditor) -> ConfiguredEditor

    var body: some View {
        // Measure with the same font and width, cap at eight lines, then let the
        // native text editor scroll without a geometry/state feedback loop.
        Text(text.wrappedValue.isEmpty ? " " : text.wrappedValue + "\n")
            .font(font)
            .lineLimit(8)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: 34, alignment: .topLeading)
            .padding(.horizontal, 5)
            .hidden()
            .accessibilityHidden(true)
            .overlay {
                configure(TextEditor(text: text))
                    .font(font)
                    .scrollContentBackground(.hidden)
                    .focusEffectDisabled()
                    .overlay(alignment: .topLeading) {
                        if text.wrappedValue.isEmpty {
                            Text(placeholder)
                                .font(placeholderFont)
                                .foregroundStyle(Spectrum.secondary)
                                .padding(.leading, 12)
                                .padding(.top, 2)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
            }
    }
}

extension View {
    func chatComposerSurface(isFocused: Bool = false) -> some View {
        padding(.horizontal, 15)
            .padding(.top, 15)
            .padding(.bottom, Spectrum.Space.sm)
            .frame(maxWidth: .infinity)
            .background(Spectrum.composer, in: RoundedRectangle(cornerRadius: Spectrum.Radius.composer, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: Spectrum.Radius.composer, style: .continuous)
                    .strokeBorder(Spectrum.composerBorder, lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .fusionKeyboardFocusRing(isFocused: isFocused, cornerRadius: Spectrum.Radius.composer)
            .shadow(color: Spectrum.composerShadow, radius: Spectrum.Metric.composerShadowBlur, y: Spectrum.Metric.composerShadowOffset)
            .shadow(color: Spectrum.composerAmbientShadow, radius: Spectrum.Metric.composerAmbientBlur, y: Spectrum.Space.xs)
    }
}

/// One stable hit target in the composer's existing trailing control slot.
struct ChatComposerPrimaryAction: View {
    enum Mode: Equatable { case stop, continueResponse, send }

    @Environment(\.fusionReduceMotion) private var reduceMotion
    @FocusState private var isFocused: Bool

    let isRunning: Bool
    let canContinue: Bool
    let draftIsEmpty: Bool
    let canSend: Bool
    let continueIsEnabled: Bool
    let unavailableReason: String?
    let accessibilityID: String
    let stop: () -> Void
    let continueResponse: () -> Void
    let send: () -> Void

    init(isRunning: Bool, canContinue: Bool, draftIsEmpty: Bool, canSend: Bool,
         continueIsEnabled: Bool = true, unavailableReason: String? = nil,
         accessibilityID: String = "chat.composer.primaryAction",
         stop: @escaping () -> Void,
         continueResponse: @escaping () -> Void, send: @escaping () -> Void) {
        self.isRunning = isRunning
        self.canContinue = canContinue
        self.draftIsEmpty = draftIsEmpty
        self.canSend = canSend
        self.continueIsEnabled = continueIsEnabled
        self.unavailableReason = unavailableReason
        self.accessibilityID = accessibilityID
        self.stop = stop
        self.continueResponse = continueResponse
        self.send = send
    }

    var mode: Mode {
        if isRunning { return .stop }
        if canContinue && draftIsEmpty { return .continueResponse }
        return .send
    }

    var systemImage: String {
        switch mode {
        case .stop: "stop.fill"
        case .continueResponse: "play.fill"
        case .send: "arrow.up"
        }
    }

    var accessibilityTitle: String {
        switch mode {
        case .stop: "Stop"
        case .continueResponse: "Continue"
        case .send: "Send"
        }
    }

    var helpText: String {
        switch mode {
        case .stop: "Stop this response"
        case .continueResponse: "Continue this response"
        case .send: "Return to send · Shift-Return for a new line"
        }
    }

    var isEnabled: Bool {
        switch mode {
        case .stop: true
        case .continueResponse: continueIsEnabled
        case .send: canSend
        }
    }

    func activate() {
        guard isEnabled else { return }
        switch mode {
        case .stop: stop()
        case .continueResponse: continueResponse()
        case .send: send()
        }
    }

    var body: some View {
        Button(action: activate) {
            FusionIconSwapView(
                systemName: systemImage,
                font: .system(size: 13, weight: .semibold),
                reduceMotion: reduceMotion
            )
            .frame(width: Spectrum.Metric.control, height: Spectrum.Metric.control)
            .contentShape(Circle())
        }
        .buttonStyle(PrimaryActionButtonStyle(isEnabled: isEnabled))
        .disabled(!isEnabled)
        .focusable()
        .focused($isFocused)
        .focusEffectDisabled()
        .fusionKeyboardFocusRing(isFocused: isFocused, isCircular: true)
        .accessibilityLabel(accessibilityTitle)
        .accessibilityIdentifier(accessibilityID)
        .help(mode == .send && !isEnabled ? unavailableReason ?? helpText : helpText)
        .accessibilityHint(mode == .send && !isEnabled ? unavailableReason ?? helpText : helpText)
    }

    private struct PrimaryActionButtonStyle: ButtonStyle {
        let isEnabled: Bool
        @Environment(\.fusionReduceMotion) private var reduceMotion

        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .foregroundStyle(Spectrum.primaryButtonText)
                .background(Spectrum.primaryButton, in: Circle())
                .opacity(isEnabled ? (configuration.isPressed ? 0.88 : 1) : 0.42)
                .scaleEffect(isEnabled && configuration.isPressed && !reduceMotion ? 0.94 : 1)
                .animation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion), value: isEnabled)
                .animation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion), value: configuration.isPressed)
        }
    }
}

private extension NativeAgentCommandOutputStatus {
    var title: String {
        switch self {
        case .running: "Running"
        case .completed: "Completed"
        case .failed: "Failed"
        case .cancelled: "Cancelled"
        case .resultUnverified: "Result available"
        }
    }

    var symbol: String {
        switch self {
        case .running: "hourglass"
        case .completed: "checkmark.circle"
        case .failed: "exclamationmark.triangle"
        case .cancelled: "xmark.circle"
        case .resultUnverified: "questionmark.circle"
        }
    }

    var color: Color {
        switch self {
        case .running, .resultUnverified: Spectrum.info
        case .completed: Spectrum.success
        case .failed: Spectrum.danger
        case .cancelled: Spectrum.secondary
        }
    }
}

struct ChatCommandOutputCard: View {
    let output: String
    let status: NativeAgentCommandOutputStatus
    let cleanupPending: Bool
    let command: String?
    let verifiedChangeSummary: String?
    @State private var revealsFinishedOutput = false
    @State private var copySucceeded: Bool?

    init(output: String, status: NativeAgentCommandOutputStatus, cleanupPending: Bool,
         command: String? = nil, verifiedChangeSummary: String? = nil) {
        self.output = output
        self.status = status
        self.cleanupPending = cleanupPending
        self.command = command
        self.verifiedChangeSummary = verifiedChangeSummary
    }

    private var expansion: Binding<Bool> {
        Binding(get: { status == .running || revealsFinishedOutput },
                set: { if status != .running { revealsFinishedOutput = $0 } })
    }

    var displayedOutput: String { ChatToolDisplayText.sanitized(output) }
    var displayedCommand: String? { command.map(ChatToolDisplayText.sanitized) }
    var displayedChangeSummary: String? { verifiedChangeSummary.map(ChatToolDisplayText.sanitized) }

    var body: some View {
        DisclosureGroup(isExpanded: expansion) {
            if output.isEmpty {
                Text(status == .running ? "Waiting for command output…" : "No command output was captured.")
                    .foregroundStyle(Spectrum.secondary)
            } else {
                if !displayedOutput.utf8.elementsEqual(output.utf8) {
                    Text(displayedOutput.isEmpty ? "Control and direction-format characters are hidden." :
                         "Control and direction-format characters are hidden. Copying uses the displayed text.")
                        .foregroundStyle(Spectrum.secondary)
                }
                if displayedOutput.isEmpty {
                    Text("The command output has no displayable text.")
                        .foregroundStyle(Spectrum.secondary)
                } else {
                    NativeAgentReviewText(text: displayedOutput, accessibilityTitle: "Latest session command output")
                        .frame(height: ChatOutputCardHeight.height(for: displayedOutput))
                    HStack {
                        Spacer(minLength: 0)
                        Button {
                            copySucceeded = ChatUnfinishedResponseView.copy(displayedOutput)
                        } label: {
                            Label(copySucceeded == true ? "Copied" : "Copy output",
                                  systemImage: copySucceeded == true ? "checkmark" : "doc.on.doc")
                        }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                        .accessibilityLabel(copySucceeded == true ? "Command output copied" : "Copy latest session command output")
                    }
                    if copySucceeded == false {
                        Text("Could not copy the output. Try again.")
                            .font(.caption)
                            .foregroundStyle(Spectrum.warning)
                    }
                }
            }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Label("Latest session command output", systemImage: "terminal")
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Label(status.title, systemImage: status.symbol)
                        .foregroundStyle(status.color)
                        .lineLimit(1)
                }
                if let displayedCommand, !displayedCommand.isEmpty {
                    Text(displayedCommand)
                        .font(.caption.monospaced())
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let displayedChangeSummary, !displayedChangeSummary.isEmpty {
                    Text(displayedChangeSummary)
                        .foregroundStyle(Spectrum.secondary)
                } else if command != nil && status != .running {
                    Text("File changes could not be verified.")
                        .foregroundStyle(Spectrum.secondary)
                }
            }
            .font(.caption.weight(.medium))
        }
        .font(.caption)
        .padding(8)
        .background(Spectrum.raised, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityIdentifier(cleanupPending ? "chat.cleanupCommandOutput" : "chat.latestCommandOutput")
        .onChange(of: output) { _, _ in copySucceeded = nil }
    }
}

struct ChatAssistantExecutionMetadataView: View {
    static let isKeyboardReachable = true
    let presentation: ChatAssistantExecutionPresentation
    @Binding var isPresented: Bool
    @FocusState private var isFocused: Bool

    var body: some View {
        Button { isPresented.toggle() } label: {
            Label("Answer details", systemImage: "ellipsis")
                .labelStyle(.iconOnly)
        }
        .buttonStyle(ChatAnswerActionStyle())
        .fixedSize()
        .focusable(Self.isKeyboardReachable)
        .focused($isFocused)
        .focusEffectDisabled()
        .fusionKeyboardFocusRing(isFocused: isFocused, cornerRadius: Spectrum.Radius.md)
        .accessibilityLabel("Answer details")
        .accessibilityIdentifier("chat.answerDetails")
        .help(presentation.accessibilityLabel)
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            Text(presentation.accessibilityLabel)
                .font(.caption)
                .textSelection(.enabled)
                .padding(Spectrum.Space.lg)
                .frame(width: 320)
        }
    }
}

struct ChatTerminalExecutionStatusView: View {
    static let isKeyboardReachable = true
    let presentation: ChatTerminalExecutionPresentation
    var detailOverride: String? = nil
    let retry: () -> Void
    let retryIsEnabled: Bool
    var openModelLimits: (() -> Void)? = nil
    @State private var showingFailureDetails = false
    @FocusState private var focusedElement: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Label(presentation.title, systemImage: presentation.systemImage)
                    .font(presentation.kind == .cancelled ? .subheadline.weight(.semibold) : .caption.weight(.medium))
                    .foregroundStyle(presentation.kind == .cancelled ? Color.primary : Color.secondary)
                    .accessibilityLabel(presentation.accessibilityLabel)

                if presentation.isRetryEligible {
                    Button("Retry", action: retry)
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                        .disabled(!retryIsEnabled)
                        .accessibilityHint("Retries the same message in this chat. Previous attempts remain available above the response.")
                }
                if let failureDetails = presentation.failureDetails {
                    Button("Answer details", systemImage: "info.circle") {
                        showingFailureDetails = true
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .focusable()
                    .focused($focusedElement, equals: "details")
                    .focusEffectDisabled()
                    .fusionKeyboardFocusRing(isFocused: focusedElement == "details", cornerRadius: Spectrum.Radius.sm)
                    .accessibilityLabel("Answer details")
                    .accessibilityIdentifier("chat.terminal.answerDetails")
                    .popover(isPresented: $showingFailureDetails, arrowEdge: .bottom) {
                        Text(verbatim: failureDetails)
                            .font(.caption)
                            .textSelection(.enabled)
                            .padding(Spectrum.Space.lg)
                            .frame(width: 320)
                    }
                }
            }
            if let detail = detailOverride ?? presentation.detail {
                Text(detail)
                    .font(presentation.kind == .cancelled ? .subheadline : .caption)
                    .foregroundStyle(presentation.kind == .cancelled ? Color.primary : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if presentation.modelLimitsAvailable, let openModelLimits {
                Button("Open model limits", action: openModelLimits)
                    .buttonStyle(.link)
                    .controlSize(.small)
                    .accessibilityIdentifier("chat.terminal.openModelLimits")
            }
            if presentation.localNetworkSettingsAvailable {
                Button("Open Local Network Settings") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork") {
                        _ = NSWorkspace.shared.open(url)
                    }
                }
                .buttonStyle(.link)
                .controlSize(.small)
                .accessibilityIdentifier("chat.terminal.localNetworkSettings")
            }
        }
        .padding(.horizontal, 12)
        .focusable(Self.isKeyboardReachable)
        .focused($focusedElement, equals: "container")
        .focusEffectDisabled()
        .fusionKeyboardFocusRing(isFocused: focusedElement == "container", cornerRadius: Spectrum.Radius.sm)
        .accessibilityElement(children: .contain)
        .onChange(of: presentation.failureDetails) { _, _ in showingFailureDetails = false }
    }
}

struct ChatReplyWaitingView: View {
    let connectionMessage: String?
    @State private var started = ContinuousClock.now

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let seconds = max(0, started.duration(to: .now).components.seconds)
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                    .accessibilityHidden(true)
                Text(connectionMessage ?? (seconds < 20 ? "Waiting for the model…" : "Still waiting for the model…"))
                    .foregroundStyle(Spectrum.secondary)
                Text("\(seconds)s")
                    .accessibilityLabel("\(seconds) seconds")
                    .monospacedDigit()
                    .foregroundStyle(Spectrum.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("chat.waitingForReply")
        }
    }
}

struct BrowserNavigationQuestionView: View {
    let review: NativeBrowserNavigationReview

    var body: some View {
        if let question = review.pending {
            ViewThatFits(in: .horizontal) {
                HStack { contents(question) }
                VStack(alignment: .leading) { contents(question) }
            }
            .padding(Spectrum.Space.sm)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: Spectrum.Radius.sm))
            .accessibilityIdentifier("chat.browser.openQuestion")
        }
    }

    @ViewBuilder private func contents(_ question: NativeBrowserNavigationReview.Question) -> some View {
        Text(question.text).font(.callout).fixedSize(horizontal: false, vertical: true)
        HStack {
            Button("Not now") { review.resolve(question.id, allow: false) }
                .accessibilityIdentifier("chat.browser.notNow")
            Button("Open") { review.resolve(question.id, allow: true) }
                .accessibilityIdentifier("chat.browser.open")
        }
    }
}
