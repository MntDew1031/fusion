import FusionCore
import SwiftUI

struct NativeSideChatView: View {
    let workspace: WorkspaceStore
    @Bindable var chat: NativeChatPaneStore
    let modelKey: NativeChatModelSelectionKey
    var models: NativeModelConnectionStore?
    var chatModels: NativeChatModelSelectionStore?
    var codex: NativeCodexSubscriptionStore?
    var claude: NativeClaudeSubscriptionStore?
    @AppStorage("fusion.native.monospacedComposer") private var monospacedComposer = false
    @ScaledMetric(relativeTo: .body) private var proseSize = Spectrum.TypeSize.body
    @FocusState private var composerFocused: Bool
    @State private var skillList = NativeSkillSlashList()
    @State private var skillDraftReviewer = NativeSkillDraftReviewer()
#if DEBUG && !FUSION_RELEASE_BUILD
    @MainActor static var messageFrameDidChange: ((UUID, CGRect) -> Void)?
#endif

    private var connectionNotice: String? { workspace.sideChatConnectionNotice(for: modelKey) }
    private var inputDisabled: Bool { workspace.sideChatKeeping || workspace.isInputFrozen || workspace.isStoppingAgentRuns || workspace.pendingSideChatDiscard != nil }
    private var isPresented: Bool { workspace.isPanelSideChatPresented && workspace.sideChat?.pane === chat }
    private var canSend: Bool {
        isPresented && !inputDisabled && workspace.chatModelChooserPresentation == nil &&
            connectionNotice == nil && chat.canSend
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
                    Text("Side Chat").font(.headline)
                    Text("Knows this chat. Nothing here is added to it.")
                        .font(.caption)
                        .foregroundStyle(Spectrum.secondary)
                }
                Spacer()
                Button("Keep as Chat") { workspace.keepSideChat() }
                    .disabled(!chat.sideChatCanKeep || workspace.sideChatKeeping || workspace.isInputFrozen)
                Button {
                    workspace.requestCloseSideChat()
                } label: {
                    Label("Close Side Chat", systemImage: "xmark").labelStyle(.iconOnly)
                }
                .disabled(workspace.sideChatKeeping || workspace.isInputFrozen)
                .help("Close Side Chat. Reopen it until Fusion quits.")
            }
            .padding(Spectrum.Space.md)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Spectrum.Space.lg) {
                    ForEach(chat.messages, content: messageRow)
                    if !chat.streamingResponse.isEmpty {
                        ChatMessageContentView(source: chat.streamingResponse, isStreaming: true)
                            .font(.system(size: proseSize))
                    }
                    if chat.isRunning, let waiting = chat.connectionQueueMessage {
                        HStack(spacing: Spectrum.Space.sm) {
                            ProgressView().controlSize(.small)
                            Text(waiting).foregroundStyle(Spectrum.secondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                    if let error = chat.errorMessage {
                        Text(error).foregroundStyle(Spectrum.secondary)
                    }
                    if chat.isRetryLastResponseAvailable {
                        Button("Retry") {
                            guard !inputDisabled else { return }
                            chat.requestRetry()
                        }
                        .disabled(inputDisabled || !chat.canRetryLastResponse)
                        .help("Retry in this side chat")
                    }
                }
                .frame(maxWidth: Spectrum.Metric.threadWidth, alignment: .leading)
                .padding(Spectrum.Space.lg)
                .frame(maxWidth: .infinity, alignment: .center)
            }
            composer
        }
        .background(Spectrum.canvas, in: UnevenRoundedRectangle(
            bottomLeadingRadius: Spectrum.Radius.panel, bottomTrailingRadius: Spectrum.Radius.panel))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Side Chat")
        .background {
            let requestID = workspace.sideChatFocusRequestID
            RetainedPaneFocusAnchor(requestID: isPresented && !inputDisabled && !workspace.quickOpen.isPresented ? requestID : nil) {
                guard isPresented, !inputDisabled, !workspace.quickOpen.isPresented,
                      let requestID, workspace.sideChatFocusRequestID == requestID,
                      workspace.sideChat?.pane === chat else { return }
                composerFocused = true
            }
        }
        .onChange(of: isPresented) { _, presented in if !presented { composerFocused = false } }
        .onChange(of: workspace.quickOpen.isPresented) { _, presented in if presented { composerFocused = false } }
        .confirmationDialog("Discard this Side Chat?", isPresented: Binding(
            get: { workspace.isConfirmingSideChatDiscard },
            set: { workspace.isConfirmingSideChatDiscard = $0 }), titleVisibility: .visible,
            presenting: workspace.pendingSideChatDiscard) { confirmation in
                Button("Discard", role: .destructive) { workspace.confirmSideChatDiscard(confirmation.id) }
                Button("Cancel", role: .cancel) { workspace.cancelSideChatDiscard(confirmation.id) }
            } message: { _ in
                Text("Keep as Chat failed. Discard this unsaved Side Chat?")
            }
        .reviewingExtensionCalls(chat.extensionApproval)
        .modifier(NativeSkillDraftReview(reviewer: skillDraftReviewer, store: chat.extensions) {
            [chat.sideExtensionProject].compactMap { $0 }
        })
    }

    private func messageRow(_ message: NativeChatPaneMessage) -> some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.sm) {
            if message.role == .user {
                HStack(alignment: .top, spacing: 0) {
                    Spacer(minLength: 0)
                        .containerRelativeFrame(.horizontal) { width, _ in
                            min(Spectrum.Metric.threadWidth, max(0, width - Spectrum.Space.xxl)) * 0.3
                        }
                    messageContent(message)
                }
                let attempts = chat.sideChatPreviousAttempts(for: message.id)
                if !attempts.isEmpty {
                    ChatPreviousAttemptsView(attempts: attempts)
                }
            } else {
                VStack(alignment: .leading, spacing: Spectrum.Space.sm) {
                    if let model = chat.answeringModel(for: message.id) {
                        Text(model)
                            .font(.caption)
                            .foregroundStyle(Spectrum.secondary)
                            .accessibilityIdentifier("chat.reply.answeringModel")
                    }
                    if let reasoning = message.reasoning {
                        ChatThinkingView(reasoning: reasoning, defaultExpansion: false)
                    }
                    messageContent(message)
                        .environment(\.skillDraftReviewer, chat.sideChatMayHoldSkillDraft(message.id) ? skillDraftReviewer : nil)
                    if let uses = chat.sideChatSkillUses[message.id] { NativeSkillUseLine(uses: uses) }
                }
            }
        }
    }

    private func messageContent(_ message: NativeChatPaneMessage) -> some View {
        let isUser = message.role == .user
        let content = message.content
        return ChatMessageContentView(source: content, isStreaming: false)
            .font(.system(size: proseSize))
            .padding(.horizontal, isUser ? Spectrum.Space.lg : 0)
            .padding(.vertical, isUser ? 10 : 0)
            .background(isUser ? Spectrum.raised : Color.clear, in: RoundedRectangle(cornerRadius: Spectrum.Radius.xxl))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(isUser ? "chat.sideChatUserMessage" : "chat.sideChatAssistantMessage")
#if DEBUG && !FUSION_RELEASE_BUILD
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                Self.messageFrameDidChange?(message.id, $0)
            }
#endif
    }

    private var composer: some View {
        let font = Font.system(size: proseSize, design: monospacedComposer ? .monospaced : .default)
        return VStack(alignment: .leading, spacing: Spectrum.Space.sm) {
            NativeModelLimitNotice(chat: chat)
            BrowserNavigationQuestionView(review: chat.browserNavigationReview)
            if let connectionNotice {
                NativeDismissibleNoticeStrip(identity: "sideChatConnection:\(connectionNotice)") {
                    Text(connectionNotice).font(.caption)
                        .foregroundStyle(Spectrum.secondary)
                        .accessibilityIdentifier("chat.sideChatConnectionNotice")
                }
            }
            NativeSkillChips(chat: chat, provider: chatModels?.provider(for: modelKey) ?? .custom)
            ChatComposerEditor(text: $chat.draft, font: font, placeholder: "Ask in Side Chat…",
                placeholderFont: .system(size: proseSize)) { editor in
                editor
                    .disabled(inputDisabled)
                    .focused($composerFocused)
                    .accessibilityLabel("Ask in Side Chat")
                    .accessibilityIdentifier("chat.sideChatComposer")
                    .background {
                        ChatComposerReturnMonitor(
                            isActive: { isPresented && !workspace.quickOpen.isPresented },
                            listKey: { skillList.handle($0, draft: chat.draft, pick: pick) },
                            send: send
                        )
                    }
            }
            HStack(spacing: Spectrum.Space.xs) {
                Spacer(minLength: Spectrum.Space.xs)
                if let models, let chatModels, let codex, let claude {
                    ChatModelPicker(disabled: inputDisabled || chat.isRunning || chat.sideChatRuntimeOwner != nil,
                        chatKey: modelKey, settingsRouter: workspace.modelSettingsRouter,
                        settingsWorkspace: workspace, chooserPaneID: chat.paneID, chooserChat: chat)
                        .environment(models).environment(chatModels).environment(codex).environment(claude)
                        .environment(\.chatGPTConnections, workspace.sideChatChatGPT)
                }
                ChatComposerPrimaryAction(isRunning: chat.isRunning, canContinue: false,
                    draftIsEmpty: chat.draft.isEmpty, canSend: canSend, unavailableReason: connectionNotice,
                    accessibilityID: "chat.sideChatPrimaryAction", stop: { chat.cancel() },
                    continueResponse: {}, send: send)
            }
        }
        .chatComposerSurface(isFocused: composerFocused)
        .modifier(NativeSkillListModifier(list: skillList, chat: chat, pick: pick))
        .frame(maxWidth: Spectrum.Metric.threadWidth)
        .padding(.horizontal, Spectrum.Space.md)
        .padding(.bottom, Spectrum.Space.lg)
    }

    /// The slash text only searched the list, so picking replaces it.
    private func pick(_ skill: NativeSkill) {
        guard !inputDisabled, chat.canPickSkill else { return }
        chat.draft = ""
        chat.pick(skill)
        composerFocused = true
    }

    private func send() {
        guard canSend, workspace.nativeCompositionIsClear() else { return }
        chat.send()
    }
}
