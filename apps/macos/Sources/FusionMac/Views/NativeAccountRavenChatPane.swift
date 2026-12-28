import AppKit
import SwiftUI

struct NativeAccountRavenChatPane: View {
    @Bindable var controller: NativeAccountRavenController
    var identity: NativeRavenIdentityPresentation
    @FocusState private var composerFocused: Bool
    @FocusState private var modelPickerFocused: Bool
    @AppStorage("fusion.native.monospacedComposer") private var monospacedComposer = false
    @ScaledMetric(relativeTo: .body) private var proseSize: CGFloat = 14
    @Environment(\.fusionReduceMotion) private var reduceMotion
    @State private var showsModels = false
    @State private var showsSharingChoices: Bool
    @State private var showsPrivacyDetails = false
    @State private var clearGeneration: String?
    @State private var nearTop = false
    @State private var followsLatest = true
    @State private var userIsScrolling = false
    @State private var olderAnchor: String?
    @State private var isDropTarget = false
    /// The file this window asked for, so another window does not show it too.
    @State private var requestedFileID: String?
    @Environment(\.homeRavenScrollAnchor) private var homeRavenScrollAnchor

    init(controller: NativeAccountRavenController, identity: NativeRavenIdentityPresentation = .standard,
         showsSharingChoices: Bool = false) {
        self.controller = controller
        self.identity = identity
        _showsSharingChoices = State(initialValue: showsSharingChoices)
    }

    private let latestAnchor = "raven-latest"
    private var canSend: Bool { controller.canSendDraft }

    var body: some View {
        VStack(spacing: 0) {
            transcript
            composer
                .frame(maxWidth: Spectrum.Metric.threadWidth)
                .padding(.horizontal, Spectrum.Space.md)
                .padding(.bottom, Spectrum.Space.lg)
                .frame(maxWidth: .infinity)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("raven.chat.root")
        .task {
            controller.refreshThread()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(4)) } catch { return }
                if NSApplication.shared.isActive { controller.refreshThread() }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            controller.refreshThread()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            controller.refreshThread()
        }
        .confirmationDialog("Clear conversation?", isPresented: Binding(
            get: { clearGeneration != nil },
            set: { if !$0 { clearGeneration = nil } }
        ), titleVisibility: .visible, presenting: clearGeneration) { generation in
            Button("Clear conversation", role: .destructive) {
                controller.clearConversation(generation: generation)
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("This clears the shared Raven conversation and stops the current reply. Updated devices clear it when they sync. Older apps may still show messages. Copies stored on your server or sent to a provider remain.")
        }
        .sheet(item: Binding(
            get: { controller.openedFile.flatMap { $0.id == requestedFileID ? $0 : nil } },
            set: { if $0 == nil { requestedFileID = nil; controller.closeOpenedFile() } }
        )) { file in
            NativeRavenFileViewer(file: file) { requestedFileID = nil; controller.closeOpenedFile() }
        }
        .sheet(isPresented: $showsPrivacyDetails) {
            VStack(alignment: .leading, spacing: Spectrum.Space.lg) {
                Text("How Raven uses your data").font(.title3.weight(.medium))
                Text("Your server").font(.headline)
                Text("Messages pass through and are stored by your Cloud. The model runs on your server.")
                Text("Third-party models").font(.headline)
                Text("Messages pass through your Cloud before reaching a third-party model. Each send can include this message and eligible earlier questions and replies for the same verified destination on this Node. Review optional sharing before sending. Synced message bodies are excluded. Files you attach go with their message. Files from earlier messages are left out unless you choose them.")
                HStack {
                    Spacer()
                    Button("Done") { showsPrivacyDetails = false }
                }
            }
            .foregroundStyle(Spectrum.text)
            .padding(Spectrum.Space.xxl)
            .frame(width: 480)
            .accessibilityIdentifier("raven.chat.privacyDetails")
        }
    }

    private var transcript: some View {
        let messages = controller.messages
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Spectrum.Space.xxl) {
                    if controller.hasOlderMessages {
                        olderButton(messages.first?.id)
                    }
                    if messages.isEmpty && !controller.isRunActive {
                        emptyState
                    }
                    ForEach(messages) { message in
                        messageRow(message)
                            .background {
                                if let homeRavenScrollAnchor {
                                    NativeHomeRavenScrollMarker(anchor: homeRavenScrollAnchor, messageID: message.id)
                                        .accessibilityHidden(true)
                                        .allowsHitTesting(false)
                                }
                            }
                            .id(message.id)
                    }
                    if controller.isThinking && !controller.isReconnecting {
                        HStack(spacing: Spectrum.Space.sm) {
                            ProgressView().controlSize(.small).accessibilityHidden(true)
                            Text("Thinking…")
                        }
                        .font(.callout)
                        .foregroundStyle(Spectrum.secondary)
                        .accessibilityIdentifier("raven.chat.thinking")
                    }
                    Color.clear.frame(height: 1).id(latestAnchor)
                }
                .frame(maxWidth: Spectrum.Metric.threadWidth, alignment: .leading)
                .padding(.horizontal, Spectrum.Space.lg)
                .padding(.vertical, Spectrum.Space.xxl)
                .frame(maxWidth: .infinity)
            }
            .coordinateSpace(name: "raven-transcript")
            .background {
                ChatScrollIntentMonitor(isNearLatest: followsLatest,
                    onUserScrollBegan: { userIsScrolling = true },
                    onUserScrollEnded: {
                        userIsScrolling = false
                        if nearTop && !followsLatest { loadOlder(messages.first?.id) }
                    },
                    onScrollPositionChanged: { followsLatest = $0 })
            }
            .onPreferenceChange(RavenHistoryTopPreference.self) { nearTop = $0 }
            .onChange(of: messages.last, initial: true) { _, _ in
                if followsLatest && !userIsScrolling && olderAnchor == nil {
                    proxy.scrollTo(latestAnchor, anchor: .bottom)
                }
            }
            .onChange(of: controller.transcriptGeneration) {
                homeRavenScrollAnchor?.discard()
                followsLatest = true
                olderAnchor = nil
                proxy.scrollTo(latestAnchor, anchor: .bottom)
            }
            .onChange(of: controller.isLoadingOlder) { _, loading in
                if !loading, let anchor = olderAnchor {
                    olderAnchor = nil
                    if messages.contains(where: { $0.id == anchor }) {
                        proxy.scrollTo(anchor, anchor: .top)
                    }
                }
            }
        }
        .accessibilityIdentifier("raven.chat.transcript")
    }

    private func olderButton(_ anchor: String?) -> some View {
        Button(controller.isLoadingOlder ? "Loading earlier messages…" : "Load earlier messages") {
            loadOlder(anchor)
        }
        .buttonStyle(.link)
        .disabled(controller.isLoadingOlder)
        .frame(maxWidth: .infinity)
        .background {
            GeometryReader { geometry in
                Color.clear.preference(key: RavenHistoryTopPreference.self,
                    value: geometry.frame(in: .named("raven-transcript")).maxY >= 0)
            }
        }
        .accessibilityIdentifier("raven.chat.olderMessages")
    }

    private func loadOlder(_ anchor: String?) {
        guard let anchor, controller.hasOlderMessages, !controller.isLoadingOlder else { return }
        controller.loadOlderMessages()
        if controller.isLoadingOlder { olderAnchor = anchor }
    }

    private var emptyState: some View {
        VStack(spacing: Spectrum.Space.md) {
            NativeRavenIdentityAvatar(identity: identity, size: 32)
            if controller.availability == .hidden {
                Text("Offline").font(.callout).foregroundStyle(Spectrum.secondary)
            } else if controller.isCheckingThread && controller.availability != .revoked && controller.availability != .signedOut {
                ProgressView("Loading Raven history…")
                    .controlSize(.small)
            } else if controller.isPeerOnline {
                Text(verbatim: identity.name).font(.title3.weight(.medium))
            } else {
                Text(controller.statusText).font(.callout).foregroundStyle(Spectrum.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, Spectrum.Space.xxl)
    }

    @ViewBuilder
    private func messageRow(_ message: NativeRavenController.Message) -> some View {
        switch message.kind {
        case .user:
            chatRow(message, isUser: true, isStreaming: false)
        case .reply(let streaming):
            chatRow(message, isUser: false, isStreaming: streaming)
        case .approval(let id, let deadline, let result):
            NativeRavenApprovalCard(controller: controller, approvalID: id, summary: message.text,
                                    deadline: deadline, result: result)
        case .status:
            EmptyView()
        }
    }

    private func chatRow(_ message: NativeRavenController.Message, isUser: Bool, isStreaming: Bool) -> some View {
        ChatMessageRow(isUser: isUser) {
            if isUser {
                VStack(alignment: .trailing, spacing: Spectrum.Space.sm) {
                    let files = controller.attachments(for: message.id)
                    if !files.isEmpty {
                        NativeRavenSavedFilesView(files: files, controller: controller) { file in
                            requestedFileID = file.id
                            controller.openFile(file)
                        }
                    }
                    // The person's own words stay exactly as typed.
                    if !message.text.isEmpty {
                        Text(verbatim: message.text)
                            .textSelection(.enabled)
                            .font(.system(size: proseSize))
                            .chatMessageBubble(isUser: true)
                    }
                }
                // Files and short text are narrower than the row. Two pictures can be wider than a small
                // window's row; with no minimum they use the left gap instead of passing the right edge.
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .trailing)
            } else {
                if identity.name != NativeAccountRavenIdentity.defaultName || identity.picture != nil {
                    HStack(spacing: Spectrum.Space.xs) {
                        NativeRavenIdentityAvatar(identity: identity, size: 16)
                        Text(verbatim: identity.name).font(.caption.weight(.medium)).foregroundStyle(Spectrum.secondary)
                    }
                    .accessibilityIdentifier("raven.message.author")
                }
                ChatMessageContentView(source: message.text, isStreaming: isStreaming, showMemoryCitations: false,
                                       isRavenReply: true, onOpenWebLink: { NSWorkspace.shared.open($0) })
                    .font(.system(size: proseSize))
                    .chatMessageBubble(isUser: false)
                if let notice = controller.omittedNotice(for: message.id) {
                    Text(notice)
                        .font(.caption)
                        .foregroundStyle(Spectrum.secondary)
                        .accessibilityIdentifier("raven.message.omittedFiles")
                }
                if let label = controller.replyModelLabel(message.id) {
                    Text(label)
                        .font(.caption)
                        .foregroundStyle(Spectrum.secondary)
                        .accessibilityIdentifier("chat.reply.answeringModel")
                }
                if !isStreaming { ChatCopyMessageButton(content: message.text, isIconOnly: true) }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(isUser ? "Your message" : "\(identity.isolatedName) message")
        .accessibilityIdentifier("raven.message.\(message.id)")
    }

    private var composer: some View {
        let editorFont = Font.system(size: proseSize, design: monospacedComposer ? .monospaced : .default)
        return VStack(alignment: .leading, spacing: Spectrum.Space.sm) {
            composerNotice
            if !controller.tray.isEmpty || controller.tray.notice != nil {
                NativeRavenAttachmentTrayView(tray: controller.tray, notice: controller.attachmentNotice)
            }
            ChatComposerEditor(text: $controller.draft, font: editorFont, placeholder: "Message \(identity.isolatedName)…",
                               placeholderFont: .system(size: proseSize)) { editor in
                editor
                    .focused($composerFocused)
                    .accessibilityLabel("Message \(identity.isolatedName)")
                    .accessibilityIdentifier("raven.chat.composer")
                    .background {
                        ChatComposerReturnMonitor(isActive: { composerFocused }, onFocus: {}, send: send)
                        NativeRavenPasteMonitor(isEnabled: controller.offersAttachments, paste: controller.addFiles)
                    }
            }
            HStack(spacing: Spectrum.Space.xs) {
                if controller.offersAttachments {
                    NativeRavenAttachButton(obstacle: controller.attachmentObstacle, add: controller.addFiles,
                                            fail: controller.tray.explain)
                }
                if controller.agentChoices.count >= 2 {
                    nodePicker
                }
                Menu {
                    Button("How Raven uses your data") { showsPrivacyDetails = true }
                    if controller.canClearThread && !controller.messages.isEmpty {
                        Button("Clear conversation", role: .destructive) { requestClear() }
                    }
                } label: {
                    Label("Chat actions", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityIdentifier("raven.chat.actions")
                Spacer(minLength: Spectrum.Space.xs)
                modelPicker
                ChatComposerPrimaryAction(isRunning: controller.isRunActive, canContinue: false,
                    draftIsEmpty: controller.draft.isEmpty && controller.tray.isEmpty, canSend: canSend,
                    accessibilityID: controller.isRunActive ? "raven.chat.stop" : "raven.chat.send",
                    stop: controller.stop, continueResponse: {}, send: send)
            }
        }
        .chatComposerSurface(isFocused: composerFocused)
        .overlay { dropHighlight }
        .overlay {
            NativeRavenDropTarget(isEnabled: controller.offersAttachments, accepts: controller.attachmentObstacle == nil,
                                  isTargeted: $isDropTarget, drop: controller.addFiles)
        }
    }

    private var dropHighlight: some View {
        ZStack {
            if isDropTarget {
                RoundedRectangle(cornerRadius: Spectrum.Radius.composer, style: .continuous)
                    .fill(Spectrum.composer.opacity(0.94))
                    .overlay {
                        RoundedRectangle(cornerRadius: Spectrum.Radius.composer, style: .continuous)
                            .strokeBorder(controller.attachmentObstacle == nil ? Spectrum.accent : Spectrum.composerBorder, lineWidth: 1.5)
                    }
                Text(controller.attachmentObstacle ?? "Drop to attach")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(controller.attachmentObstacle == nil ? Spectrum.text : Spectrum.secondary)
                    .padding(Spectrum.Space.lg)
            }
        }
        .animation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion), value: isDropTarget)
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private var composerNotice: some View {
        if controller.hasSharedRun {
            Text(controller.statusText)
                .font(.caption)
                .foregroundStyle(Spectrum.secondary)
                .accessibilityIdentifier("raven.chat.sharedRunStatus")
        }
        if controller.isReconnecting {
            HStack(spacing: Spectrum.Space.sm) {
                ProgressView().controlSize(.small).accessibilityHidden(true)
                Text("Reconnecting…")
                    .accessibilityIdentifier("raven.chat.reconnecting")
                if let notice = controller.connectionNotice {
                    Text(notice).transition(.opacity)
                }
            }
            .font(.caption)
            .foregroundStyle(Spectrum.secondary)
            .animation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion), value: controller.connectionNotice)
        }
        if let error = controller.chatError ?? controller.historyError {
            HStack(alignment: .top, spacing: Spectrum.Space.sm) {
                Label(error, systemImage: "exclamationmark.circle")
                    .foregroundStyle(Spectrum.warning)
                    .accessibilityIdentifier("raven.chat.error")
                Spacer(minLength: 0)
                if controller.isThreadFull {
                    Button("Clear…", action: requestClear).buttonStyle(.link)
                } else if controller.lastStartExpiredPrompt != nil {
                    Button("Retry", action: controller.retryExpiredPrompt).buttonStyle(.link)
                } else if controller.chatError == nil {
                    Button("Retry", action: controller.refreshThread).buttonStyle(.link)
                }
                Button("Dismiss", systemImage: "xmark") {
                    if controller.chatError != nil { controller.dismissChatError() }
                    else { controller.dismissHistoryError() }
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
            }
            .font(.caption)
        }
        if controller.recoverableDraft != nil {
            Button("Restore submitted message", action: controller.restoreSubmittedDraft)
                .font(.caption)
                .buttonStyle(.link)
                .disabled(!controller.draft.isEmpty)
        }
        if let notice = controller.privacyNotice {
            Text(notice).font(.caption).foregroundStyle(Spectrum.secondary)
                .accessibilityIdentifier("raven.chat.privacyStatus")
        }
        if let recipient = controller.selectedRecipient {
            VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
                Text("To \(recipient)").fontWeight(.medium)
                if controller.showsCloudNotice {
                    HStack(alignment: .top, spacing: Spectrum.Space.sm) {
                        Text("Messages pass through and are stored by your Cloud.")
                        if !controller.isExternalRecipient {
                            Spacer(minLength: 0)
                            Button("Hide data notice for now", systemImage: "xmark") {
                                controller.dismissCloudNotice()
                            }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .accessibilityIdentifier("raven.chat.dismissCloudNotice")
                        }
                    }
                    if !controller.isExternalRecipient && !controller.cloudNoticeSavedForCurrentAccount {
                        Button("Don't show again") {
                            controller.neverShowCloudNotice()
                        }
                        .buttonStyle(.link)
                        .accessibilityIdentifier("raven.chat.neverShowCloudNotice")
                    }
                }
                if controller.isExternalRecipient {
                    Text("By default, this message and eligible earlier questions and replies with this recipient on this Node may be sent.")
                    DisclosureGroup(isExpanded: $showsSharingChoices) {
                        VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
                            Toggle("Include earlier questions and replies from Your server", isOn: privacyChoice(\.priorLocal))
                                .accessibilityIdentifier("raven.chat.priorLocal")
                                .disabled(!controller.canSend)
                            Toggle("Include earlier questions and replies from other verified providers", isOn: privacyChoice(\.priorOtherProviders))
                                .accessibilityIdentifier("raven.chat.priorOtherProviders")
                                .disabled(!controller.canSend)
                            Toggle("Include synced chat titles, project names and descriptions", isOn: privacyChoice(\.syncedContext))
                                .accessibilityIdentifier("raven.chat.syncedContext")
                                .disabled(!controller.canSend || !controller.accountAllowsSyncedContext)
                            earlierFiles
                            Text(controller.accountAllowsSyncedContext
                                 ? "Choices apply to this send. Synced message bodies are excluded."
                                 : "Synced context is off for this account. Other choices apply to this send.")
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, Spectrum.Space.xs)
                    } label: {
                        Text(extraSharingLabel)
                    }
                    .accessibilityIdentifier("raven.chat.sharingChoices")
                }
            }
            .font(.caption)
            .foregroundStyle(Spectrum.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("raven.chat.sharingDisclosure")
        }
    }

    @ViewBuilder
    private var earlierFiles: some View {
        let files = controller.earlierFiles
        if !files.isEmpty {
            Text("Earlier files").fontWeight(.medium).padding(.top, Spectrum.Space.xs)
            ViewThatFits(in: .vertical) {
                earlierFileList(files)
                ScrollView { earlierFileList(files) }
            }
            .frame(maxHeight: 180)
        }
    }

    private func earlierFileList(_ files: [NativeAccountRavenEarlierFile]) -> some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
            ForEach(files) { file in
                let obstacle = controller.obstacle(file)
                Toggle(isOn: Binding(get: { controller.privacyChoices.earlierFiles.contains(file.id) },
                                     set: { controller.chooseEarlierFile(file, include: $0) })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(file.attachment.name) · \(file.attachment.sizeLabel)").lineLimit(1).truncationMode(.middle)
                        if let obstacle { Text(obstacle) }
                    }
                }
                .disabled(!controller.canSend || obstacle != nil)
                .accessibilityIdentifier("raven.chat.earlierFile")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var extraSharingLabel: String {
        let choices = controller.privacyChoices
        let count = [choices.priorLocal, choices.priorOtherProviders, choices.syncedContext].filter { $0 }.count + choices.earlierFiles.count
        return count == 0 ? "Choose what else to share" : "Additional sources for this send (\(count))"
    }

    private func privacyChoice(_ key: WritableKeyPath<NativeAccountRavenPrivacyChoices, Bool>) -> Binding<Bool> {
        Binding(get: { controller.privacyChoices[keyPath: key] },
                set: { controller.choosePrivacy(key, include: $0) })
    }

    private var nodePicker: some View {
        Menu {
            ForEach(controller.agentChoices) { agent in
                Button { controller.selectAgent(agent.id) } label: {
                    if agent.id == controller.selectedAgentID { Label(agent.name, systemImage: "checkmark") }
                    else { Text(agent.name) }
                }
            }
        } label: {
            Text(controller.agentChoices.first { $0.id == controller.selectedAgentID }?.name ?? "Raven")
                .lineLimit(1)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(controller.isRunActive)
        .accessibilityLabel("Raven node")
        .accessibilityIdentifier("raven.chat.agentPicker")
    }

    @ViewBuilder
    private var modelPicker: some View {
        if controller.supportsModels {
            ChatModelPickerButton(title: controller.modelSelectionLabel,
                route: controller.selectedModel.map(controller.modelProviderLabel),
                isPresented: showsModels, isEnabled: !controller.isRunActive,
                focus: $modelPickerFocused) { showsModels.toggle() }
                .accessibilityLabel("Model and connection for the next message")
                .accessibilityValue([controller.modelSelectionLabel,
                    controller.selectedModel.map(controller.modelProviderLabel)]
                    .compactMap { $0 }.joined(separator: ", "))
                .accessibilityIdentifier("chat.modelChooser")
                .sheet(isPresented: $showsModels) {
                    NativeRavenModelCatalogSheet(controller: controller)
                }
        }
    }

    private func requestClear() {
        if controller.canClearThread { clearGeneration = controller.transcriptGeneration }
    }

    private func send() {
        guard canSend else { return }
        followsLatest = true
        controller.sendDraft()
    }
}

private struct RavenHistoryTopPreference: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

private struct NativeRavenModelCatalogSheet: View {
    let controller: NativeAccountRavenController
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    var body: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.md) {
            Text("Model & connection").font(.system(size: Spectrum.TypeSize.control, weight: .medium))
            TextField("Find a model…", text: $query)
            ScrollView {
                LazyVStack(spacing: Spectrum.Space.xs) {
                    ForEach(controller.models.filter { model in
                        query.isEmpty || model.name.localizedStandardContains(query) ||
                            model.id.localizedStandardContains(query) ||
                            controller.modelProviderLabel(model).localizedStandardContains(query)
                    }, id: \.id) { model in
                        let isSelected = model.id == controller.selectedModel?.id
                        Button {
                            controller.selectModel(model.id)
                            dismiss()
                        } label: {
                            HStack(spacing: Spectrum.Space.sm) {
                                VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
                                    Text(model.name).lineLimit(2)
                                    Text(controller.modelProviderLabel(model))
                                        .font(.caption).foregroundStyle(Spectrum.secondary)
                                }
                                Spacer(minLength: Spectrum.Space.xs)
                                if isSelected {
                                    Image(systemName: "checkmark").font(.caption).accessibilityHidden(true)
                                }
                            }
                            .padding(.horizontal, Spectrum.Space.md)
                            .padding(.vertical, Spectrum.Space.sm)
                            .frame(maxWidth: .infinity, minHeight: Spectrum.Metric.menuRow, alignment: .leading)
                            .background(isSelected ? Spectrum.selection : Color.clear,
                                        in: RoundedRectangle(cornerRadius: Spectrum.Radius.md))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }
            }
            HStack {
                if controller.canResetModelSelection {
                    Button("Use default model") {
                        controller.resetModelSelection()
                        dismiss()
                    }
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(Spectrum.Space.lg)
        .frame(width: 460, height: 360)
        .background(Spectrum.raised)
        .accessibilityIdentifier("raven.chat.modelCatalog")
    }
}
