import SwiftUI

struct NativeSideChatView: View {
    let workspace: WorkspaceStore
    @Bindable var chat: NativeChatPaneStore
    let modelKey: NativeChatModelSelectionKey
    var models: NativeModelConnectionStore?
    var chatModels: NativeChatModelSelectionStore?
    var codex: NativeCodexSubscriptionStore?
    var claude: NativeClaudeSubscriptionStore?

    private var connectionNotice: String? { workspace.sideChatConnectionNotice(for: modelKey) }
    private var inputDisabled: Bool { workspace.sideChatKeeping || workspace.isInputFrozen || workspace.isStoppingAgentRuns }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Side Chat").font(.headline)
                Spacer()
                Button("Keep as Chat") { workspace.keepSideChat() }
                    .disabled(!chat.sideChatCanKeep || workspace.sideChatKeeping || workspace.isInputFrozen)
                Button {
                    workspace.closeSideChat()
                } label: {
                    Label("Close Side Chat", systemImage: "xmark").labelStyle(.iconOnly)
                }
                .disabled(workspace.sideChatKeeping || workspace.isInputFrozen)
                .help("Close Side Chat")
            }
            .padding(12)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(chat.messages) { message in
                        if message.role == .user {
                            Text(message.content).textSelection(.enabled)
                            let attempts = chat.sideChatPreviousAttempts(for: message.id)
                            if !attempts.isEmpty {
                                ChatPreviousAttemptsView(attempts: attempts)
                            }
                        } else {
                            if let model = chat.answeringModel(for: message.id) {
                                Text(model).font(.caption).foregroundStyle(Spectrum.secondary)
                            }
                            ChatMessageContentView(source: message.content, isStreaming: false)
                        }
                    }
                    if !chat.streamingResponse.isEmpty {
                        ChatMessageContentView(source: chat.streamingResponse, isStreaming: true)
                    }
                    if chat.isRunning, let waiting = chat.connectionQueueMessage {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(waiting).foregroundStyle(Spectrum.secondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                    if let error = chat.errorMessage {
                        Text(error).foregroundStyle(.secondary)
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
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
            }
            Divider()
            NativeModelLimitNotice(chat: chat)
                .padding(.horizontal, 12)
            if let connectionNotice {
                NativeDismissibleNoticeStrip(identity: "sideChatConnection:\(connectionNotice)") {
                Text(connectionNotice).font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("chat.sideChatConnectionNotice")
                    .padding(.horizontal, 12)
                }
            }
            HStack(alignment: .bottom) {
                TextField("Ask in Side Chat", text: $chat.draft, axis: .vertical)
                    .lineLimit(1...5)
                    .accessibilityIdentifier("chat.sideChatComposer")
                    .disabled(inputDisabled)
                if let models, let chatModels, let codex, let claude {
                    ChatModelPicker(disabled: inputDisabled || chat.isRunning || chat.sideChatRuntimeOwner != nil,
                        chatKey: modelKey)
                        .environment(models).environment(chatModels).environment(codex).environment(claude)
                        .environment(\.chatGPTConnections, workspace.sideChatChatGPT)
                }
                if chat.isRunning {
                    Button("Stop") { chat.cancel() }
                } else {
                    Button {
                        guard !inputDisabled else { return }
                        _ = chat.send()
                    } label: {
                        Label("Send to Side Chat", systemImage: "arrow.up").labelStyle(.iconOnly)
                    }
                    .disabled(!chat.canSend || inputDisabled || connectionNotice != nil)
                    .help(connectionNotice ?? "Send to Side Chat")
                    .accessibilityHint(connectionNotice ?? "Send to Side Chat")
                }
            }
            .padding(12)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Side Chat")
        .reviewingExtensionCalls(chat.extensionApproval)
    }
}
