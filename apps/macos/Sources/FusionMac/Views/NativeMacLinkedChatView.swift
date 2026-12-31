#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
import FusionCore
import SwiftUI

enum NativeMacWorkspaceDestination: Equatable {
    case chat(String)
    case newChat(String)
    case newProjectlessChat
}

/// Rows for one linked Mac. The host's catalog is the only source of project and
/// chat names; an offline link keeps the last catalog visible.
struct NativeMacLinkedSidebarSection: View {
    let client: NativeMacLinkedChatClient
    @Binding var selection: String?
    let openChat: (String) -> Void
    let onNewChat: (String) -> Void
    var selectedNewProjectID: String? = nil
    var peerName: String? = nil
    var onNewProjectlessChat: (() -> Void)? = nil

    @State private var collapsedProjects: Set<String> = []
    @State private var hoveredChat: String?
    @State private var hoveredProject: String?
    @State private var showsSavedDraft = false
    @State private var retrying = false
    @State private var retryMessage: String?


    private var isOnline: Bool { client.connection == .online }
    private var computerName: String { client.computerName ?? peerName ?? "Linked Mac" }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Spectrum.Space.sm) {
                Image(systemName: "desktopcomputer")
                    .font(.system(size: Spectrum.TypeSize.control))
                    .foregroundStyle(Spectrum.secondary)
                Text(computerName)
                    .font(.system(size: Spectrum.TypeSize.control, weight: .medium))
                    .foregroundStyle(Spectrum.text)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Text(statusText)
                    .font(.system(size: Spectrum.TypeSize.caption))
                    .foregroundStyle(isOnline ? Spectrum.success : Spectrum.secondary)
                    .accessibilityIdentifier("linkedMac.connection")
            }
            .padding(.horizontal, Spectrum.Space.sm)
            .frame(height: Spectrum.Metric.sidebarSectionHeight)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            .accessibilityLabel("\(computerName), \(statusText)")

            if client.allowsRemoteWrites, client.chats.isEmpty, !isOnline, let run = client.activeRun {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    if client.canRetryStart {
                        Button("Try sending again") { retryPendingAction(stop: false) }
                            .disabled(retrying)
                    } else if run.stopping && client.canStop {
                        Button("Try Stop again") { retryPendingAction(stop: true) }
                            .disabled(retrying)
                    }
                }
                .controlSize(.small)
                .padding(.horizontal, Spectrum.Space.sm)
            }
            if let retryMessage {
                Text(retryMessage)
                    .font(.system(size: Spectrum.TypeSize.small))
                    .foregroundStyle(Spectrum.secondary)
                    .padding(.horizontal, Spectrum.Space.sm)
            }
            if client.allowsRemoteWrites, client.withdrawnDraft != nil {
                Button("Unsent draft") { showsSavedDraft = true }
                    .controlSize(.small)
                    .padding(.horizontal, Spectrum.Space.sm)
                    .popover(isPresented: $showsSavedDraft) {
                        NativeMacWithdrawnDraftEditor(client: client)
                            .frame(width: 290)
                    }
            }

            ForEach(client.projects, id: \.projectID) { project in
                projectRows(project)
            }

            let projectless = client.chats.filter { $0.projectID == nil }
            if !projectless.isEmpty || client.canStartProjectlessChat {
                HStack {
                    Text("Chats")
                        .font(.system(size: Spectrum.TypeSize.caption, weight: .medium))
                        .foregroundStyle(Spectrum.secondary)
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    if client.canStartProjectlessChat, let onNewProjectlessChat {
                        Button(action: onNewProjectlessChat) {
                            Image(systemName: "plus")
                                .foregroundStyle(Spectrum.subtleText)
                                .frame(width: Spectrum.Metric.control, height: Spectrum.Metric.control)
                        }
                        .buttonStyle(.borderless)
                        .help("New chat without a project on \(computerName)")
                        .accessibilityLabel("New chat without a project on \(computerName)")
                        .accessibilityIdentifier("sidebar.linkedMac.projectlessCompose")
                    }
                }
                .padding(.horizontal, Spectrum.Space.sm)
                .padding(.top, Spectrum.Space.sm)
                .padding(.bottom, Spectrum.Space.xs)
                ForEach(projectless, id: \.threadID) { chat in chatRow(chat) }
            }

            if client.projects.isEmpty && projectless.isEmpty {
                Text(isOnline ? "No shared chats" : "Shared chats appear when this Mac connects.")
                    .font(.system(size: Spectrum.TypeSize.small))
                    .foregroundStyle(Spectrum.secondary)
                    .padding(.horizontal, Spectrum.Space.sm)
                    .padding(.vertical, Spectrum.Space.sm)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("sidebar.linkedMac")
    }

    private var statusText: String {
        switch client.connection {
        case .online: "Online"
        case .checking: "Connecting"
        case .offline: "Offline"
        case .unsupported: "Unavailable"
        case .revoked: "Unpaired"
        }
    }

    private func projectRows(_ project: NativeLinkedCatalogMessage.Project) -> some View {
        let chats = client.chats.filter { $0.projectID == project.projectID }
        let expanded = !collapsedProjects.contains(project.projectID)
        let selected = selectedNewProjectID == project.projectID
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Spectrum.Space.xs) {
                Button {
                    if expanded { collapsedProjects.insert(project.projectID) }
                    else { collapsedProjects.remove(project.projectID) }
                } label: {
                    HStack(spacing: Spectrum.Space.xs) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .foregroundStyle(Spectrum.secondary)
                        Text(project.name)
                            .foregroundStyle(Spectrum.text)
                            .lineLimit(1)
                    }
                    .font(.system(size: Spectrum.TypeSize.control))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(project.name), \(expanded ? "expanded" : "collapsed")")
                if client.actions.contains(.newChat) {
                    Button { onNewChat(project.projectID) } label: {
                        Image(systemName: "plus")
                            .foregroundStyle(isOnline ? Spectrum.subtleText : Spectrum.tertiary)
                            .frame(width: Spectrum.Metric.control, height: Spectrum.Metric.control)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .disabled(!isOnline)
                    .help("New chat in \(project.name) on \(computerName)")
                    .accessibilityLabel("New chat in \(project.name) on \(computerName)")
                    .accessibilityIdentifier("sidebar.linkedMac.projectCompose.\(project.projectID)")
                }
            }
            .padding(.horizontal, Spectrum.Space.sm)
            .frame(height: Spectrum.Metric.sidebarRow)
            .background(selected ? Spectrum.selection : (hoveredProject == project.projectID ? Spectrum.interactive : Color.clear),
                        in: RoundedRectangle(cornerRadius: Spectrum.Radius.md))
            .onHover { hovering in
                if hovering { hoveredProject = project.projectID }
                else if hoveredProject == project.projectID { hoveredProject = nil }
            }
            .accessibilityValue(selected ? "Current page" : (expanded ? "Expanded" : "Collapsed"))
            if expanded {
                ForEach(chats, id: \.threadID) { chat in chatRow(chat).padding(.leading, 22) }
            }
        }
    }

    private func retryPendingAction(stop: Bool) {
        retrying = true
        retryMessage = nil
        Task {
            defer { retrying = false }
            do {
                if stop { try await client.stop() }
                else { try await client.retryStart() }
            } catch {
                retryMessage = "Could not finish. Try again when the other Mac is connected."
            }
        }
    }

    private func chatRow(_ chat: NativeLinkedCatalogMessage.Chat) -> some View {
        let selected = selection == chat.threadID
        return Button {
            selection = chat.threadID
            openChat(chat.threadID)
        } label: {
            HStack(spacing: Spectrum.Space.xs) {
                Text(chat.title)
                    .font(.system(size: Spectrum.TypeSize.control))
                    .foregroundStyle(selected ? Spectrum.text : Spectrum.body)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if chat.activity == .running || chat.activity == .needsApproval {
                    Image(systemName: chat.activity == .needsApproval ? "exclamationmark.circle" : "circle.dotted")
                        .foregroundStyle(chat.activity == .needsApproval ? Spectrum.warning : Spectrum.secondary)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, Spectrum.Space.sm)
            .frame(height: Spectrum.Metric.sidebarRow)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(selected ? Spectrum.selection : (hoveredChat == chat.threadID ? Spectrum.interactive : Color.clear),
                    in: RoundedRectangle(cornerRadius: Spectrum.Radius.md))
        .onHover { hovering in
            if hovering { hoveredChat = chat.threadID }
            else if hoveredChat == chat.threadID { hoveredChat = nil }
        }
        .sidebarRowLayout()
        .accessibilityLabel("Chat: \(chat.title)")
        .accessibilityValue(selected ? "Selected" : "Not selected")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("linkedMac.chat.\(chat.threadID)")
        .help("\(chat.title) on \(computerName)")
    }
}

private struct NativeMacWithdrawnDraftEditor: View {
    let client: NativeMacLinkedChatClient

    var body: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.sm) {
            Text("This chat is no longer shared. You can copy your draft.")
                .foregroundStyle(Spectrum.secondary)
            TextEditor(text: Binding(get: { client.withdrawnDraft?.text ?? "" },
                                     set: { client.withdrawnDraft?.text = $0 }))
                .frame(height: 72)
                .disabled(client.withdrawnDraft == nil)
                .accessibilityLabel("Unsent draft")
        }
        .padding(Spectrum.Space.md)
    }
}

/// A chat on the other Mac. The remote client owns all send, Stop, approval and
/// history transitions; this view keeps only draft and presentation state.
struct NativeMacLinkedChatView: View {
    let client: NativeMacLinkedChatClient
    let threadID: String?
    let newProjectID: String?
    var isNewProjectless = false
    var onBack: (() -> Void)? = nil

    @State private var actionError: String?
    @State private var isSubmitting = false
    @State private var isReadingOlder = false
    @State private var historyScrollID: UUID?
    @FocusState private var composerFocused: Bool

    private var draftDestination: NativeMacLinkedChatClient.DraftDestination? {
        if let threadID = threadID ?? mappedNewThread { return .thread(threadID) }
        if isNewProjectless || newProjectID != nil { return .newChat(newProjectID) }
        return nil
    }
    private var draft: String {
        draftDestination.map { client.draft(for: $0) } ?? ""
    }
    private var draftBinding: Binding<String> {
        guard let destination = draftDestination else { return .constant("") }
        return Binding(get: { client.draft(for: destination) },
                       set: { client.setDraft($0, for: destination) })
    }

    private var isOnline: Bool { client.connection == .online }
    private var mappedNewThread: String? {
        guard threadID == nil, let run = client.activeRun, matchesNewDestination(run),
              let thread = run.threadID,
              client.selectedThread == thread else { return nil }
        return thread
    }
    private var displayedChat: NativeLinkedCatalogMessage.Chat? {
        guard let shownThread = threadID ?? mappedNewThread else { return nil }
        return client.chats.first { $0.threadID == shownThread }
    }
    private var displayedProject: NativeLinkedCatalogMessage.Project? {
        client.projects.first { $0.projectID == (newProjectID ?? displayedChat?.projectID) }
    }
    private var displayedHistory: [NativeLinkedHistoryMessage.Entry] {
        guard let shownThread = threadID ?? mappedNewThread,
              client.selectedThread == shownThread else { return [] }
        return client.historyForDisplay
    }
    private var displayedLocalTurns: [NativeMacLinkedChatClient.LocalTurn] {
        let turns = client.localTurns(for: threadID ?? mappedNewThread)
        guard threadID == nil else { return turns }
        return turns.filter { matchesNewDestination($0.run) }
    }
    private var displayedRun: NativeMacLinkedChatClient.Run? {
        guard let run = client.activeRun else { return nil }
        let matches: Bool
        if let threadID { matches = run.threadID == threadID }
        else { matches = matchesNewDestination(run) &&
            (run.threadID == nil || run.threadID == client.selectedThread) }
        guard matches else { return nil }
        if !run.isActive && displayedHistory.contains(where: { $0.runID == run.id && $0.role == .assistant }) {
            return nil
        }
        return run
    }
    private func matchesNewDestination(_ run: NativeMacLinkedChatClient.Run) -> Bool {
        if isNewProjectless { return run.createsProjectlessChat == true }
        return newProjectID != nil && run.projectID == newProjectID
    }

    private var showsWithdrawnDraft: Bool {
        guard let withdrawn = client.withdrawnDraft else { return false }
        if let threadID { return withdrawn.threadID == threadID }
        return withdrawn.threadID == nil && newProjectID == withdrawn.projectID
    }

    private var destinationReady: Bool {
        if let threadID { return client.selectedThread == threadID && displayedChat != nil }
        if isNewProjectless { return client.canStartProjectlessChat && !isAwaitingNewThread }
        if let newProjectID {
            return client.actions.contains(.newChat) && !isAwaitingNewThread && client.projects.contains { $0.projectID == newProjectID }
        }
        return false
    }
    private var isAwaitingNewThread: Bool {
        guard threadID == nil, let run = displayedRun else { return false }
        return run.started && run.finish != nil && run.threadID == nil
    }
    private var canSend: Bool {
        client.allowsRemoteWrites && isOnline && !isSubmitting && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        client.activeRun?.isActive != true && destinationReady
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Spectrum.Space.lg) {
                    if let older = client.olderHistory, !older.isEmpty,
                       let shownThread = threadID ?? mappedNewThread, client.selectedThread == shownThread {
                        Button(isReadingOlder ? "Loading earlier messages…" : "Load earlier messages") { readOlder() }
                            .disabled(!isOnline || isReadingOlder)
                            .font(.system(size: Spectrum.TypeSize.small))
                            .frame(maxWidth: .infinity)
                    }
                    ForEach(displayedHistory, id: \.id) { message in messageRow(message).id(message.id) }
                    if client.allowsRemoteWrites {
                        ForEach(displayedLocalTurns) { turn in localTurnRow(turn) }
                        if let run = displayedRun { runStatusRow(run) }
                    }
                    if displayedHistory.isEmpty && displayedLocalTurns.isEmpty && displayedRun == nil {
                        Text(!isOnline ? "Reconnect to load shared history." :
                             (client.isLoadingHistory ? "Loading shared history…" :
                             (isNewProjectless ? "Start a chat without a project." :
                                 newProjectID == nil ? "No shared messages yet." : "Start a chat in this shared project.")))
                            .font(.system(size: Spectrum.TypeSize.body))
                            .foregroundStyle(Spectrum.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.top, Spectrum.Space.xxl)
                    }
                    if let shownThread = threadID ?? mappedNewThread, client.selectedThread == shownThread,
                       let error = client.historyError {
                        HStack(spacing: Spectrum.Space.sm) {
                            Text(historyErrorText(error))
                                .foregroundStyle(Spectrum.warning)
                            if error != .chatUnavailable {
                                Button("Try again") { retryHistory() }
                                    .disabled(!isOnline || client.isLoadingHistory)
                            }
                        }
                        .font(.system(size: Spectrum.TypeSize.small))
                    }
                    if let actionError = actionError ?? client.sharingRefusal {
                        Text(actionError)
                            .font(.system(size: Spectrum.TypeSize.small))
                            .foregroundStyle(Spectrum.warning)
                            .accessibilityIdentifier("linkedMac.chat.error")
                    }
                }
                .scrollTargetLayout()
                .frame(maxWidth: Spectrum.Metric.threadWidth, alignment: .leading)
                .padding(Spectrum.Space.lg)
                .frame(maxWidth: .infinity)
            }
            .scrollPosition(id: $historyScrollID, anchor: .top)
            .onChange(of: threadID ?? mappedNewThread) { historyScrollID = nil }
            if client.allowsRemoteWrites {
                if showsWithdrawnDraft {
                    NativeMacWithdrawnDraftEditor(client: client)
                        .frame(maxWidth: Spectrum.Metric.threadWidth)
                } else {
                    composer
                }
            }
        }
        .background(Spectrum.canvas)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Chat on \(client.computerName ?? "linked Mac")")
        .task(id: "\(threadID ?? "new"):\(client.connection)") {
            guard let threadID, isOnline else { return }
            do { try await client.open(threadID) }
            catch { actionError = "Could not load this chat from the other Mac." }
        }
    }

    private var header: some View {
        HStack(spacing: Spectrum.Space.md) {
            if let onBack {
                Button(action: onBack) { Image(systemName: "chevron.left") }
                    .buttonStyle(.borderless)
                    .help("Back to chats")
                    .accessibilityLabel("Back to chats")
            }
            VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
                Text(displayedChat?.title ?? (newProjectID == nil && !isNewProjectless ? "Shared chat" : "New chat"))
                    .font(.system(size: Spectrum.TypeSize.heading, weight: .semibold))
                    .lineLimit(1)
                Text("\(client.computerName ?? "Linked Mac")\(displayedProject.map { " · \($0.name)" } ?? "")")
                    .font(.system(size: Spectrum.TypeSize.small))
                    .foregroundStyle(Spectrum.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if !isOnline {
                Label("Offline", systemImage: "wifi.slash")
                    .font(.system(size: Spectrum.TypeSize.small))
                    .foregroundStyle(Spectrum.secondary)
            } else if !client.allowsRemoteWrites {
                Text("Read-only")
                    .font(.system(size: Spectrum.TypeSize.small))
                    .foregroundStyle(Spectrum.secondary)
            }
        }
        .padding(.horizontal, Spectrum.Space.lg)
        .frame(height: 58)
    }

    private func messageRow(_ message: NativeLinkedHistoryMessage.Entry) -> some View {
        let isUser = message.role == .user
        return HStack(alignment: .top) {
            if isUser { Spacer(minLength: Spectrum.Space.xxl) }
            VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
                if let text = message.text, !text.isEmpty {
                    ChatMessageContentView(source: text, isStreaming: false)
                        .font(.system(size: Spectrum.TypeSize.body))
                }
                if message.hasAttachment {
                    Label("Attachment on the other Mac", systemImage: "paperclip")
                        .font(.system(size: Spectrum.TypeSize.small))
                        .foregroundStyle(Spectrum.secondary)
                }
            }
            .padding(.horizontal, isUser ? Spectrum.Space.lg : 0)
            .padding(.vertical, isUser ? 10 : 0)
            .background(isUser ? Spectrum.raised : Color.clear,
                        in: RoundedRectangle(cornerRadius: Spectrum.Radius.xxl))
            if !isUser { Spacer(minLength: Spectrum.Space.xxl) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(isUser ? "You" : "Assistant"): \(message.text ?? "Attachment")")
        .accessibilityIdentifier("linkedMac.chat.message")
    }

    @ViewBuilder
    private func localTurnRow(_ turn: NativeMacLinkedChatClient.LocalTurn) -> some View {
        if let prompt = turn.prompt {
            HStack {
                Spacer(minLength: Spectrum.Space.xxl)
                Text(prompt)
                    .font(.system(size: Spectrum.TypeSize.body))
                    .padding(.horizontal, Spectrum.Space.lg)
                    .padding(.vertical, 10)
                    .background(Spectrum.raised,
                                in: RoundedRectangle(cornerRadius: Spectrum.Radius.xxl))
            }
            .accessibilityIdentifier("linkedMac.chat.pendingPrompt")
        }
        if let reply = turn.reply, !reply.isEmpty {
            ChatMessageContentView(source: reply, isStreaming: turn.run.isActive)
                .font(.system(size: Spectrum.TypeSize.body))
                .accessibilityIdentifier("linkedMac.chat.liveReply")
        }
    }

    @ViewBuilder
    private func runStatusRow(_ run: NativeMacLinkedChatClient.Run) -> some View {
        if let approval = run.approval {
            VStack(alignment: .leading, spacing: Spectrum.Space.md) {
                Label(approval.result == nil ? "Review this action from \(client.computerName ?? "the other Mac")"
                      : "Review answered", systemImage: "checkmark.shield")
                    .font(.system(size: Spectrum.TypeSize.control, weight: .medium))
                Text(approval.summary)
                    .font(.system(size: Spectrum.TypeSize.body))
                    .textSelection(.enabled)
                if let result = approval.result {
                    Text(result ? "Approved" : "Denied")
                        .font(.system(size: Spectrum.TypeSize.small))
                        .foregroundStyle(Spectrum.secondary)
                } else {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        if client.approvalHasExpired(approval) {
                            Text("Approval expired")
                                .font(.system(size: Spectrum.TypeSize.small))
                                .foregroundStyle(Spectrum.secondary)
                        } else if approval.submitted {
                            Text("Waiting for the other Mac…")
                                .font(.system(size: Spectrum.TypeSize.small))
                                .foregroundStyle(Spectrum.secondary)
                        } else if !client.actions.contains(.approve) {
                            Text("Answer on the Mac running this chat.")
                                .font(.system(size: Spectrum.TypeSize.small))
                                .foregroundStyle(Spectrum.secondary)
                        } else {
                            HStack(spacing: Spectrum.Space.sm) {
                                Button("Decline") { decide(false, approvalID: approval.id) }
                                Button("Approve") { decide(true, approvalID: approval.id) }
                            }
                            .buttonStyle(.bordered)
                            .disabled(!client.canDecide(approvalID: approval.id))
                        }
                    }
                }
            }
            .padding(Spectrum.Space.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Spectrum.raised, in: RoundedRectangle(cornerRadius: Spectrum.Radius.md))
            .accessibilityIdentifier("linkedMac.chat.approval")
        }
        if run.isActive {
            HStack(spacing: Spectrum.Space.sm) {
                ProgressView().controlSize(.small)
                Text(run.stopping ? "Stopping on the other Mac…" : "Working on the other Mac…")
                    .foregroundStyle(Spectrum.secondary)
            }
            .font(.system(size: Spectrum.TypeSize.small))
            .accessibilityElement(children: .combine)
        } else if run.error == .deliveryUnconfirmed {
            Text("Delivery couldn’t be confirmed. Check the chat history before sending it again.")
                .font(.system(size: Spectrum.TypeSize.small))
                .foregroundStyle(Spectrum.secondary)
        } else if let error = run.error, error != .deviceOff {
            Text("The other Mac ended this reply (\(error.rawValue.replacingOccurrences(of: "_", with: " "))).")
                .font(.system(size: Spectrum.TypeSize.small))
                .foregroundStyle(Spectrum.warning)
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.sm) {
            if !isOnline {
                Text("Reconnect to send or answer approvals.")
                    .font(.system(size: Spectrum.TypeSize.small))
                    .foregroundStyle(Spectrum.secondary)
            } else if isAwaitingNewThread {
                Text("Waiting for the other Mac to list this chat…")
                    .font(.system(size: Spectrum.TypeSize.small))
                    .foregroundStyle(Spectrum.secondary)
            }
            ChatComposerEditor(text: draftBinding, font: .system(size: Spectrum.TypeSize.body),
                               placeholder: "Message on \(client.computerName ?? "linked Mac")…",
                               placeholderFont: .system(size: Spectrum.TypeSize.body)) { editor in
                editor
                    .focused($composerFocused)
                    .disabled(!isOnline || client.activeRun?.isActive == true || isSubmitting)
                    .accessibilityLabel("Message on the other Mac")
                    .accessibilityIdentifier("linkedMac.chat.composer")
            }
            HStack(spacing: Spectrum.Space.sm) {
                modelMenu
                Spacer(minLength: 0)
                if displayedRun?.isActive == true, client.canRetryStart {
                    Button("Try sending again") { retryStart() }
                        .disabled(isSubmitting)
                        .accessibilityIdentifier("linkedMac.chat.retrySend")
                } else if client.actions.contains(.stop), let run = displayedRun, run.isActive {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        let canStop = client.canStop
                        if run.stopping {
                            Text(canStop ? "Try Stop again" : "Stopping…")
                                .font(.system(size: Spectrum.TypeSize.small))
                                .foregroundStyle(Spectrum.secondary)
                        }
                        ChatComposerPrimaryAction(isRunning: true, canContinue: false,
                            draftIsEmpty: draft.isEmpty, canSend: false,
                            accessibilityID: "linkedMac.chat.stop", stop: stop,
                            continueResponse: {}, send: {})
                            .disabled(!canStop)
                    }
                } else {
                    ChatComposerPrimaryAction(isRunning: false, canContinue: false,
                        draftIsEmpty: draft.isEmpty, canSend: canSend,
                        unavailableReason: isOnline ? "Choose a shared chat and enter a message." : "Reconnect to send a message.",
                        accessibilityID: "linkedMac.chat.send", stop: {},
                        continueResponse: {}, send: send)
                        .keyboardShortcut(.return, modifiers: .command)
                }
            }
        }
        .chatComposerSurface(isFocused: composerFocused)
        .frame(maxWidth: Spectrum.Metric.threadWidth)
        .padding(.horizontal, Spectrum.Space.md)
        .padding(.bottom, Spectrum.Space.lg)
    }

    private var modelMenu: some View {
        Menu {
            Button("Default on other Mac") { selectModel(nil) }
            Divider()
            ForEach(client.models, id: \.id) { model in
                Button(model.name) { selectModel(model.id) }
            }
            Divider()
            Button("Refresh models") { refreshModels() }
                .disabled(!isOnline || client.isRefreshingModels)
        } label: {
            Label(selectedModelName, systemImage: "cpu")
                .lineLimit(1)
        }
        .disabled(!isOnline || displayedRun?.isActive == true)
        .accessibilityLabel("Model on the other Mac: \(selectedModelName)")
        .accessibilityIdentifier("linkedMac.chat.model")
    }

    private var selectedModelName: String {
        guard let selectedModelID = client.selectedModelID else { return "Default model" }
        return client.models.first { $0.id == selectedModelID }?.name ?? "Model unavailable"
    }

    private func selectModel(_ id: String?) {
        do { try client.selectModel(id); actionError = nil }
        catch { actionError = "That model is no longer available on the other Mac." }
    }

    private func refreshModels() {
        Task {
            do { try await client.refreshModels(); actionError = nil }
            catch { actionError = "Could not refresh models on the other Mac." }
        }
    }

    private func send() {
        guard canSend else { return }
        guard let destination = draftDestination else { return }
        isSubmitting = true
        actionError = nil
        Task {
            defer { isSubmitting = false }
            do {
                try await client.sendDraft(to: destination)
            } catch NativeMacLinkedChatClient.WriteFailure.retryableStart {
                actionError = "This draft is still waiting to be sent."
            } catch {
                actionError = client.sharingRefusal ?? "Could not confirm the send. Check the other Mac before trying again."
            }
        }
    }

    private func retryHistory() {
        Task {
            do { try await client.retryHistory(); actionError = nil }
            catch { actionError = "Could not load messages from the other Mac." }
        }
    }

    private func retryStart() {
        guard client.canRetryStart, !isSubmitting else { return }
        isSubmitting = true
        Task {
            defer { isSubmitting = false }
            do { try await client.retryStart(); actionError = nil }
            catch { actionError = "Could not send the draft. Try again when the other Mac is connected." }
        }
    }

    private func stop() {
        Task {
            do { try await client.stop(); actionError = nil }
            catch { actionError = client.sharingRefusal ?? "Could not confirm Stop on the other Mac." }
        }
    }

    private func decide(_ allow: Bool, approvalID: String) {
        Task {
            do { try await client.decide(allow: allow, approvalID: approvalID); actionError = nil }
            catch { actionError = client.sharingRefusal ?? "This approval is no longer available. Check the other Mac." }
        }
    }

    private func readOlder() {
        isReadingOlder = true
        Task {
            defer { isReadingOlder = false }
            do { try await client.readOlder(); actionError = nil }
            catch { actionError = "Could not load earlier messages from the other Mac." }
        }
    }

    private func historyErrorText(_ error: NativeLinkedHistoryMessage.Refusal) -> String {
        switch error {
        case .chatUnavailable: "This chat is no longer shared by the other Mac."
        case .refreshRequired: "The chat changed. Open it again to refresh its history."
        case .notReady: "Shared history is not available yet."
        }
    }
}
#endif
