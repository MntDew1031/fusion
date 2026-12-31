import AppKit
import FusionCore
import SwiftUI

enum SidebarChatDeletionCopy {
    static let recoverable = "Move to Trash. You can undo this for 30 days."

    static func singleMessage(title: String, recoverable: Bool) -> String {
        recoverable ? Self.recoverable : "“\(title)” and its local messages will be permanently deleted."
    }
}

struct SidebarProjectSharingMenu: View {
    let state: NativeSettingsWorkspaceRouter.ProjectSharingMenuState
    let busy: Bool
    let setSharing: (Bool) -> Void
    let openSettings: () -> Void

    var body: some View {
        if let checked = state.isChecked {
            Toggle("Share with linked devices", isOn: Binding(get: { checked }, set: setSharing))
                .disabled(state.action == nil || busy)
        } else {
            Button("Share with linked devices") {}
                .disabled(true)
        }
        if let explanation = state.explanation {
            Button(message(for: explanation)) {}
                .disabled(true)
            if explanation != .checking {
                Button("Open Linked Phones Settings…", action: openSettings)
            }
        }
    }

    private func message(for explanation: NativeSettingsWorkspaceRouter.ProjectSharingMenuState.Explanation) -> String {
        switch explanation {
        case .checking: "Checking project sharing…"
        case .unavailable: "Project sharing is currently unavailable."
        case .unresolvedShares: "Some saved shares could not be matched to a folder."
        case .ambiguousAccess: "Choose the remembered folder access in Settings."
        case .needsRememberedAccess: "Remember this folder with agent access in Settings."
        case .shareLimit: "The shared-project limit is reached."
        }
    }
}

struct SidebarRows: Equatable {
    var threads: [NativeChatThreadRecord] = []
    var projectOrder: [String] = []
    var knownProjects: [NativeChatProjectReference] = []
    var pinnedIDs: Set<UUID> = []
    var collapsedProjects: Set<String> = []
    var selectedProject: NativeChatProjectReference?
    var showsArchivedChats = false
    var isSearching = false
    var searchIssue: String?
    var showsNoMatches = false
    var hasSearchQuery = false

    var pinned: [NativeChatThreadRecord] {
        showsArchivedChats ? [] : threads.filter { pinnedIDs.contains($0.id) }
    }
    var unpinned: [NativeChatThreadRecord] { threads.filter { !pinnedIDs.contains($0.id) } }
    var projectGroups: [NativeChatProjectGroup] {
        NativeChatProjectGroup.groups(threads: unpinned, selected: selectedProject, order: projectOrder,
                                      known: knownProjects, isSearch: hasSearchQuery)
    }
}

@Observable @MainActor final class SidebarRowUpdates {
    private(set) var displayed = SidebarRows()
    @ObservationIgnored private var pending: SidebarRows?

    func schedule(_ rows: SidebarRows) {
        let alreadyScheduled = pending != nil
        pending = rows
        guard !alreadyScheduled else { return }

        // Keep the displayed rows stable for this main-queue turn.
        DispatchQueue.main.async { [weak self] in
            guard let self, let latest = pending else { return }
            pending = nil
            if latest != displayed { displayed = latest }
        }
    }
}

struct SidebarView: View {
    @Environment(NativeConnectionStore.self) private var connection
    @Environment(NativeCodexSubscriptionStore.self) private var codex
    @Environment(NativeClaudeSubscriptionStore.self) private var claude
    @Environment(\.chatGPTConnections) private var chatGPTConnections
    @Environment(\.openWindow) private var openWindow
    @Environment(\.displayScale) private var displayScale
    @Environment(\.fusionReduceMotion) private var reduceMotion
    @Environment(NativeChatLibraryService.self) private var chats
    @Environment(NativeChatSyncDriver.self) private var chatSync: NativeChatSyncDriver?
    @Environment(NativeUpdateController.self) private var updates: NativeUpdateController?
    @Environment(NativeDeviceServices.self) private var deviceServices: NativeDeviceServices?
    @Environment(NativeDeviceLinkHost.self) private var linkedPhones: NativeDeviceLinkHost?
    @Environment(NativeSettingsWorkspaceRouter.self) private var settingsRouter: NativeSettingsWorkspaceRouter?
    @Environment(NativeRavenController.self) private var ravenController: NativeRavenController?
    @Environment(NativeAccountRavenController.self) private var accountRavenController: NativeAccountRavenController?
#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
    @Environment(\.macLinks) private var macLinks: NativeMacLinkedDevices?
    var macDestination: Binding<NativeMacWorkspaceDestination?>? = nil
#endif
    @AppStorage("fusion.native.dismissedUpdateBuild") private var dismissedUpdateBuild = -1
    @Bindable var workspace: WorkspaceStore
    var memoryVaultName: String? = nil
    var ravenDestination: NativeRavenSidebarDestination? = nil
    var showsDailyBrief = false
    var openDailyBrief: (() -> Void)? = nil
    var closeDailyBrief: () -> Void = {}
    @State private var topPadding: CGFloat = 0

    @State private var collapsedProjects: Set<String> = []
    @State private var rowUpdates = SidebarRowUpdates()
    @State private var reorder = SidebarReorder()
    @State private var hoveredChat: UUID?
    @State private var hoveredProject: String?
    @State private var hoveredRail: String?
    @State private var isSearching = false
    @State private var portability: ChatPortabilityView.Request?
    @State private var showingLocalChatTrash = false
    @State private var sharingResult: ProjectSharingResult?
    @State private var sharingRefreshID = UUID()
    @State private var sharingActionInProgress = false
    @FocusState private var focusedChatAction: UUID?
    @FocusState private var focusedChatRename: UUID?
    @FocusState private var searchFocused: Bool

    private var requestedRows: SidebarRows {
        let threads = workspace.recentChats
        let query = workspace.chatSearchQuery
        let isSearching = workspace.isSearchingArchivedChats
        let issue = workspace.archivedChatSearchIssue
        return SidebarRows(
            threads: threads, projectOrder: chats.sidebarOrder.order.projects,
            knownProjects: chats.sidebarOrder.order.listedProjects, pinnedIDs: chats.pinnedChatIDs, collapsedProjects: collapsedProjects,
            selectedProject: workspace.selectedChatProject, showsArchivedChats: workspace.showsArchivedChats,
            isSearching: isSearching, searchIssue: issue,
            showsNoMatches: workspace.canUseChatLibrary && threads.isEmpty && !isSearching && issue == nil &&
                !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            hasSearchQuery: !query.isEmpty)
    }
    private var currentChatID: UUID? {
        guard !isViewingMac, !workspace.isRavenSelected, !showsDailyBrief, workspace.destination != .memory else { return nil }
        return workspace.focusedChatThreadID ??
            workspace.chatStore(for: workspace.layout.workPanel.primaryPaneID)?.selectedThreadID
    }
    private var isViewingMac: Bool {
#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
        macDestination?.wrappedValue != nil && macLinks?.client != nil
#else
        false
#endif
    }
    private func leaveMac() {
#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
        macDestination?.wrappedValue = nil
#endif
    }
    private func selectChat(_ id: UUID) {
        leaveMac()
        closeDailyBrief()
        workspace.selectChat(threadID: id)
    }

    private func revealPendingChatRename() {
        guard let rename = workspace.pendingChatRename,
              ObjectIdentifier(chats) == rename.libraryIdentity,
              let thread = chats.thread(id: rename.threadID) else { return }
        if let project = thread.project { collapsedProjects.remove(project.key) }
    }

    private func selectRaven(paired: Bool = false) {
        leaveMac()
        closeDailyBrief()
        workspace.selectRaven(paired: paired)
    }

    private func selectionBinding(for threadID: UUID) -> Binding<Bool> {
        Binding(
            get: { workspace.isChatSelected(threadID) },
            set: { wantsSelection in
                guard wantsSelection != workspace.isChatSelected(threadID) else { return }
                workspace.toggleChatSelection(threadID: threadID)
            }
        )
    }

    @ViewBuilder
    private func chatRowLabel(_ thread: NativeChatThreadRecord, isCurrent: Bool) -> some View {
        HStack(spacing: Spectrum.Space.xs) {
            if thread.lineage != nil {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: Spectrum.TypeSize.small))
                    .foregroundStyle(Spectrum.secondary)
                    .accessibilityHidden(true)
            }
            Text(thread.title)
                .foregroundStyle(isCurrent ? Spectrum.text : Spectrum.body)
                .font(.system(size: Spectrum.TypeSize.control))
                .lineLimit(1)
                .truncationMode(.tail)
                .anchorPreference(key: SidebarLayoutBounds.self, value: .bounds) { ["chatTitle:" + thread.id.uuidString: $0] }
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            if chats.hasRunningResponse(threadID: thread.id) {
                ProgressView().controlSize(.mini)
                    .fixedSize()
                    .accessibilityLabel("Running: \(thread.title)")
            }
        }
        .padding(.horizontal, Spectrum.Space.sm)
        .frame(height: Spectrum.Metric.sidebarRow)
        .contentShape(Rectangle())
    }

    /// Search results and archived chats show the saved order but do not change it.
    private func canReorder(_ rows: SidebarRows) -> Bool {
        !rows.showsArchivedChats && !rows.hasSearchQuery && !workspace.isSelectingChats
    }

    private func move(_ item: SidebarItem, to target: SidebarItem, after: Bool) {
        chats.sidebarOrder.update { $0.move(item, to: target, after: after) }
    }

    @ViewBuilder
    private func moveActions(_ item: SidebarItem, among siblings: [SidebarItem]) -> some View {
        if siblings.count > 1 {
            Button("Move up") {
                guard let place = siblings.firstIndex(of: item), place > 0 else { return }
                move(item, to: siblings[place - 1], after: false)
            }
            .disabled(siblings.first == item)
            Button("Move down") {
                guard let place = siblings.firstIndex(of: item), place < siblings.count - 1 else { return }
                move(item, to: siblings[place + 1], after: true)
            }
            .disabled(siblings.last == item)
            Divider()
        }
    }

    /// One list the user can put in order. Its chats move only within it.
    private func chatRows(_ threads: [NativeChatThreadRecord], canReorder: Bool) -> some View {
        let siblings = canReorder ? threads.map { SidebarItem.chat($0.id) } : []
        return ForEach(threads) { thread in chatRow(thread, among: siblings) }
    }

    @ViewBuilder
    private func chatListActions(_ thread: NativeChatThreadRecord) -> some View {
        if chats.usesFolderStorage {
            let pinned = chats.pinnedChatIDs.contains(thread.id)
            let archived = chats.archivedChatIDs.contains(thread.id)
            if !archived {
                Button(pinned ? "Unpin chat" : "Pin chat") {
                    workspace.setChatListFlag(.pinned, value: !pinned, threadID: thread.id)
                }
                .disabled(!chats.canChangeListFlags(threadID: thread.id))
            }
            Button(archived ? "Restore chat" : "Archive chat") {
                workspace.setChatListFlag(.archived, value: !archived, threadID: thread.id)
            }
            .disabled(!chats.canChangeListFlags(threadID: thread.id))
        }
    }

    @ViewBuilder
    private func chatRow(_ thread: NativeChatThreadRecord, among siblings: [SidebarItem]) -> some View {
        let isCurrent = currentChatID == thread.id
        let lineage = ChatLineagePresentation(thread: thread,
            parent: thread.lineage.flatMap { chats.thread(id: $0.parentThreadID) })
        Group {
            if workspace.isSelectingChats {
                let isSelected = workspace.isChatSelected(thread.id)
                Toggle(isOn: selectionBinding(for: thread.id)) {
                    chatRowLabel(thread, isCurrent: isCurrent)
                }
                .toggleStyle(.checkbox)
                .accessibilityLabel("Select chat \(thread.title)")
                .accessibilityValue(isSelected ? "Selected" : "Not selected")
                .accessibilityAddTraits(isCurrent ? .isSelected : [])
            } else {
                let showsActions = hoveredChat == thread.id || focusedChatAction == thread.id
                ZStack(alignment: .trailing) {
                    if let rename = workspace.pendingChatRename, rename.threadID == thread.id {
                        TextField("Chat title", text: $workspace.chatRenameDraft)
                            .textFieldStyle(.plain)
                            .font(.system(size: Spectrum.TypeSize.control))
                            .padding(.horizontal, Spectrum.Space.sm)
                            .frame(height: Spectrum.Metric.sidebarRow)
                            .focused($focusedChatRename, equals: thread.id)
                            .onSubmit { workspace.confirmChatRename(rename.id) }
                            .onExitCommand { workspace.cancelChatRename(rename.id) }
                            .onAppear { focusedChatRename = thread.id }
                            .onChange(of: focusedChatRename) { old, new in
                                if old == thread.id && new != thread.id { workspace.cancelChatRename(rename.id) }
                            }
                            .accessibilityIdentifier("sidebar.chat.inlineRename")
                    } else {
                        Button { selectChat(thread.id) } label: {
                            chatRowLabel(thread, isCurrent: isCurrent)
                                .padding(.trailing, showsActions ? Spectrum.Metric.control : 0)
                        }
                        .buttonStyle(.plain)
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                        .focusEffectDisabled()
                        .accessibilityHidden(true)
                        .sidebarReorderHandle(.chat(thread.id), among: siblings, in: reorder, click: { double in
                            if double {
                                workspace.requestChatRename(threadID: thread.id)
                            } else {
                                selectChat(thread.id)
                            }
                        }) {
                            move(.chat(thread.id), to: $0.target, after: $0.after)
                        }
                        .overlay {
                            SidebarChatAccessibility(
                                label: lineage?.chatAccessibilityLabel(title: thread.title) ?? "Chat: \(thread.title)",
                                isCurrent: isCurrent,
                                help: lineage?.text ?? thread.title,
                                select: { selectChat(thread.id) })
                        }
                        .contextMenu {
                            moveActions(.chat(thread.id), among: siblings)
                            chatListActions(thread)
                            Button("Export chat…") { portability = .export(thread.id) }
                            Button("Rename…") { workspace.requestChatRename(threadID: thread.id) }
                                .disabled(!chats.canMutate)
                            Button("Delete…", role: .destructive) { workspace.requestChatDelete(threadID: thread.id) }
                                .disabled(!chats.canMutate || workspace.chatDeletionProgress != nil)
                        }
                        Menu {
                            moveActions(.chat(thread.id), among: siblings)
                            chatListActions(thread)
                            Button("Export chat…") { portability = .export(thread.id) }
                            Button("Rename…") { workspace.requestChatRename(threadID: thread.id) }
                                .disabled(!chats.canMutate)
                            Button("Delete…", role: .destructive) { workspace.requestChatDelete(threadID: thread.id) }
                                .disabled(!chats.canMutate || workspace.chatDeletionProgress != nil)
                        } label: {
                            Image(systemName: "ellipsis")
                                .frame(width: Spectrum.Metric.control, height: Spectrum.Metric.control)
                                .contentShape(Rectangle())
                        }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden)
                        .frame(width: Spectrum.Metric.control, height: Spectrum.Metric.control)
                        .foregroundStyle(Spectrum.secondary)
                        .focused($focusedChatAction, equals: thread.id)
                        .focusEffectDisabled()
                        .accessibilityLabel("Actions for \(thread.title)")
                        .opacity(showsActions ? 1 : 0)
                        .allowsHitTesting(showsActions)
                        .animation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion), value: hoveredChat == thread.id || focusedChatAction == thread.id)
                    }
                }
                .onHover { hovering in
                    if hovering { hoveredChat = thread.id }
                    else if hoveredChat == thread.id { hoveredChat = nil }
                }
            }
        }
        .background {
            let isHovered = hoveredChat == thread.id
            RoundedRectangle(cornerRadius: Spectrum.Radius.md, style: .continuous)
                .fill(isCurrent ? Spectrum.selection : (isHovered ? Spectrum.interactive : Color.clear))
                .animation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion), value: isCurrent)
                .animation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion), value: isHovered)
                .anchorPreference(key: SidebarLayoutBounds.self, value: .bounds) { ["chatFill:" + thread.id.uuidString: $0] }
        }
        .sidebarRowLayout()
        .sidebarReorderFrame(.chat(thread.id), in: reorder)
        .help(lineage?.text ?? thread.title)
    }


    private var accountStatus: SidebarAccountStatusPresentation {
        let mergedState = chatGPTConnections?.mergedState
        let codexFailed: Bool = if let mergedState { mergedState == .signInAgain }
            else if case .failed = codex.state { true } else { false }
        let claudeFailed: Bool = if case .failed = claude.state { true } else { false }
        return .init(fusionAccountName: connection.connected?.account.displayName,
              codexIsConnected: mergedState == nil ? codex.isConnected : chatGPTConnections?.activeMergedRegistrationID != nil,
              codexIsConnecting: mergedState == nil ? codex.isConnecting : mergedState == .connecting || mergedState == .checking,
              claudeIsConnected: claude.isConnected, claudeIsConnecting: claude.isConnecting,
              fusionNeedsAttention: connection.hasError, codexHasFailed: codexFailed, claudeHasFailed: claudeFailed)
    }

    private func presentChatSearch(_ presented: Bool) {
        isSearching = presented
        if !presented { workspace.chatSearchQuery = "" }
    }

    private var sidebarHeader: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: Spectrum.Space.sm) {
                FusionWordmark()
                Spacer(minLength: 0)
                Button("New chat", systemImage: "square.and.pencil") {
                    leaveMac()
                    closeDailyBrief()
                    workspace.createChat()
                }
                    .labelStyle(.iconOnly)
                    .buttonStyle(FusionInteractiveSurfaceButtonStyle(pressedScale: 0.94))
                    .focusEffectDisabled()
                    .frame(width: Spectrum.Metric.control, height: Spectrum.Metric.control)
                    .disabled(!workspace.canCreateChat)
                    .help("New chat outside any project (Command-N)")
                    .anchorPreference(key: SidebarLayoutBounds.self, value: .bounds) { ["headerFirst": $0] }
                Button("Search chats", systemImage: "magnifyingglass") { presentChatSearch(!isSearching) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(FusionInteractiveSurfaceButtonStyle(pressedScale: 0.94))
                    .focusEffectDisabled()
                    .frame(width: Spectrum.Metric.control, height: Spectrum.Metric.control)
                    .foregroundStyle(workspace.chatSearchQuery.isEmpty ? Spectrum.secondary : Spectrum.accent)
                    .disabled(!workspace.canUseChatLibrary)
                    .popover(isPresented: Binding(get: { isSearching }, set: presentChatSearch)) {
                        HStack(spacing: Spectrum.Space.sm) {
                            Image(systemName: "magnifyingglass").foregroundStyle(Spectrum.secondary)
                            TextField("Search chats", text: $workspace.chatSearchQuery)
                                .textFieldStyle(.plain)
                                .focused($searchFocused)
                                .focusEffectDisabled()
                                .onSubmit {
                                    let before = workspace.focusedChatThreadID
                                    workspace.openUniqueChatSearchResult()
                                    if workspace.focusedChatThreadID != before { leaveMac() }
                                }
                                .onKeyPress(.escape) {
                                    presentChatSearch(false)
                                    return .handled
                                }
                            if !workspace.chatSearchQuery.isEmpty {
                                Button("Clear search", systemImage: "xmark.circle.fill") { workspace.chatSearchQuery = "" }
                                    .labelStyle(.iconOnly).buttonStyle(.plain).focusEffectDisabled()
                            }
                        }
                        .padding(.horizontal, Spectrum.Space.md)
                        .frame(minHeight: 32)
                        .background(Spectrum.raised, in: RoundedRectangle(cornerRadius: Spectrum.Radius.md, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: Spectrum.Radius.md, style: .continuous)
                                .strokeBorder(Spectrum.subtleSeparator, lineWidth: 1)
                                .allowsHitTesting(false)
                        }
                        .fusionKeyboardFocusRing(isFocused: searchFocused, cornerRadius: Spectrum.Radius.md)
                        .padding(Spectrum.Space.sm)
                        .frame(width: 268)
                        .onAppear { searchFocused = true }
                        .onExitCommand { presentChatSearch(false) }
                    }
                    .accessibilityLabel("Search chats")
                    .accessibilityIdentifier("sidebar.searchChats")
                    .anchorPreference(key: SidebarLayoutBounds.self, value: .bounds) { ["headerSearch": $0] }
                    .help("Search recent chats")
                Button("Select chats", systemImage: "checklist") {
                    leaveMac()
                    workspace.beginChatSelection()
                }
                    .labelStyle(.iconOnly)
                    .buttonStyle(FusionInteractiveSurfaceButtonStyle(pressedScale: 0.94))
                    .focusEffectDisabled()
                    .frame(width: Spectrum.Metric.control, height: Spectrum.Metric.control)
                    .disabled(!workspace.canSelectChats || workspace.isSelectingChats)
                    .accessibilityLabel("Select chats")
                    .help("Select chats")
                Menu {
                    if chats.usesFolderStorage {
                        Button(workspace.showsArchivedChats ? "Show active chats" : "Show archived chats",
                               systemImage: "archivebox") { workspace.toggleArchivedChats() }
                            .disabled(!workspace.canShowArchivedChats)
                    }
                    Button(workspace.isWorkPanelShown ? "Hide work panel" : "Show work panel",
                           systemImage: "sidebar.right") {
                        workspace.setPanelCollapsed(workspace.isWorkPanelShown)
                    }
                    .disabled(!workspace.canToggleWorkPanel)
                    .accessibilityIdentifier("workspace.toggleWorkPanel")
                    Menu("Layout", systemImage: "rectangle.split.2x1") {
                        ForEach(LayoutPreset.allCases, id: \.self) { preset in
                            Button(preset.title) { workspace.requestPreset(preset) }
                        }
                    }
                    .disabled(!workspace.canRequestLayoutPreset)
                    .accessibilityIdentifier("workspace.layoutMenu")
                    Menu("Add work tab", systemImage: "plus") {
                        ForEach(WorkspaceWorkPanelTabBar.addableKinds, id: \.self) { kind in
                            Button(WorkspaceWorkPanelTabBar.addMenuTitle(for: kind), systemImage: kind.symbol) {
                                workspace.add(kind)
                            }
                        }
                    }
                    .disabled(!workspace.canAddPane)
                    .accessibilityIdentifier("workspace.addPaneMenu")
                } label: {
                    Image(systemName: "ellipsis")
                        .frame(width: Spectrum.Metric.control, height: Spectrum.Metric.control)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden)
                .foregroundStyle(Spectrum.secondary)
                .accessibilityLabel("Workspace controls")
                .help("Show or hide the work panel, change layout, or add a work tab")
            }
            .frame(height: Spectrum.Metric.sidebarHeaderHeight)
            .padding(.horizontal, Spectrum.Space.lg)

            Button {
                leaveMac()
                closeDailyBrief()
                workspace.createChat()
            } label: {
                Label("New chat", systemImage: "square.and.pencil")
                    .font(.system(size: Spectrum.TypeSize.control))
                    .padding(.horizontal, Spectrum.Space.sm)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: Spectrum.Metric.sidebarRow)
                    .contentShape(Rectangle())
            }
            .buttonStyle(FusionInteractiveSurfaceButtonStyle(pressedScale: 0.99))
            .focusEffectDisabled()
            .padding(.horizontal, Spectrum.Space.sm)
            .disabled(!workspace.canCreateChat)
            .help("New chat outside any project (Command-N)")

            let credential = connection.connected?.credentialKey
            let hasCachedRaven = connection.ravenIdentity.showsCachedIdentity(for: credential)
            if ravenDestination == .account, let accountRavenController {
                let current = accountRavenController.presentationMatches(credential)
                ravenRow(
                    identity: connection.ravenIdentity.presentation(for: credential),
                    status: hasCachedRaven && !accountRavenController.shouldShowInSidebar ? "Offline"
                        : (current ? accountRavenController.statusText : "Checking Cloud account"),
                    presence: current ? accountRavenController.presenceStatus : .offline,
                    selected: !isViewingMac && !showsDailyBrief && workspace.isRavenSelected && !workspace.isPairedRavenSelected,
                    action: { selectRaven() }
                )
                .contextMenu {
                    if let ravenController, ravenController.isLinked {
                        Button("Open paired Raven") { selectRaven(paired: true) }
                    }
                }
            } else if ravenDestination == .paired, let ravenController {
                ravenRow(
                    status: ravenController.statusText,
                    presence: ravenController.presenceStatus,
                    selected: !isViewingMac && !showsDailyBrief && workspace.isRavenSelected,
                    action: { selectRaven(paired: true) }
                )
            }
        }
        .padding(.bottom, 1)
    }

    private func ravenRow(identity: NativeRavenIdentityPresentation = .standard,
                          status: String, presence: NativeRavenController.PresenceStatus,
                          selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: Spectrum.Space.sm) {
                NativeRavenIdentityAvatar(identity: identity, size: 15)
                    .frame(width: 16, height: 16)
                Text(verbatim: identity.name)
                    .font(.system(size: Spectrum.TypeSize.control, weight: selected ? .medium : .regular))
                    .foregroundStyle(Spectrum.text)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Text(status)
                    .font(.caption)
                    .foregroundStyle(Spectrum.secondary)
                    .lineLimit(1)
                RavenStatusIndicator(status: presence)
            }
            .padding(.horizontal, Spectrum.Space.sm)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: Spectrum.Metric.sidebarRow)
            .background(selected ? Spectrum.selection : Color.clear,
                        in: RoundedRectangle(cornerRadius: Spectrum.Radius.md, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(FusionInteractiveSurfaceButtonStyle(pressedScale: 0.99))
        .padding(.horizontal, Spectrum.Space.sm)
        .help("Open \(identity.isolatedName) (\(status))")
        .accessibilityLabel("\(identity.isolatedName), \(status)")
        .accessibilityValue(selected ? "Current page" : "")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("sidebar.raven")
    }

    private struct ProjectSharingRequest: Equatable {
        let services: ObjectIdentifier
        let host: ObjectIdentifier
        let router: ObjectIdentifier
        let snapshot: NativeDeviceLinkHost.ProjectSharingSnapshot
        let availableProjects: [NativeDeviceLinkHost.ProjectChoice]
        let rememberedRevisions: [ProjectGrantID: UInt64]
        let refreshID: UUID
    }

    private struct ProjectSharingResult {
        let request: ProjectSharingRequest
        let lookup: NativeSettingsWorkspaceRouter.ProjectSharingMenuLookup?
    }

    private var projectSharingRequest: ProjectSharingRequest? {
        guard workspace.canUseChatLibrary, !workspace.showsArchivedChats, !workspace.isSelectingChats,
              !workspace.hasPendingConfirmation, let deviceServices, deviceServices.state == .ready,
              deviceServices.chats === chats, workspace.chatLibrary === chats,
              let services = deviceServices.projects, services.recoveryState == .idle,
              let host = linkedPhones, let router = settingsRouter,
              let snapshot = host.presentedProjectSharing, host.projectSharingSnapshot() == snapshot,
              snapshot.profileID == deviceServices.profileID, snapshot.profileID == chats.ownerID else { return nil }
        let revisions = Dictionary((workspace.projects?.remembered ?? []).map { ($0.id, $0.revision) },
                                   uniquingKeysWith: max)
        return .init(services: ObjectIdentifier(services), host: ObjectIdentifier(host), router: ObjectIdentifier(router),
                     snapshot: snapshot, availableProjects: host.availableProjects, rememberedRevisions: revisions,
                     refreshID: sharingRefreshID)
    }

    private func loadProjectSharingMenu(for request: ProjectSharingRequest?) async {
        guard let request, let host = linkedPhones, let router = settingsRouter,
              let services = deviceServices?.projects, projectSharingRequest == request else { return }
        do {
            let lookup = try await router.projectSharingMenuLookup(profileID: request.snapshot.profileID,
                projectServices: services, host: host, isCurrent: { projectSharingRequest == request })
            guard !Task.isCancelled, projectSharingRequest == request else { return }
            sharingResult = .init(request: request, lookup: lookup)
        } catch {
            guard !Task.isCancelled, projectSharingRequest == request else { return }
            sharingResult = .init(request: request, lookup: nil)
        }
    }

    @ViewBuilder
    private func projectSharingActions(_ project: NativeChatProjectReference) -> some View {
        if linkedPhones != nil {
            let request = projectSharingRequest
            let result = sharingResult?.request == request ? sharingResult : nil
            let state: NativeSettingsWorkspaceRouter.ProjectSharingMenuState =
                if request == nil { .unavailable }
                else if let result { result.lookup?.state(for: project.key) ?? .unavailable }
                else { .checking }

            SidebarProjectSharingMenu(state: state, busy: sharingActionInProgress, setSharing: { wantsSharing in
                guard let request, let lookup = result?.lookup else { return }
                applyProjectSharing(wantsSharing, for: project, request: request, lookup: lookup)
            }, openSettings: {
                settingsRouter?.requestSettingsTab(.account)
                openWindow(id: FusionSettingsView.windowID)
            })
        }
    }

    private func applyProjectSharing(_ wantsSharing: Bool, for project: NativeChatProjectReference,
                                     request: ProjectSharingRequest,
                                     lookup: NativeSettingsWorkspaceRouter.ProjectSharingMenuLookup) {
        let action: NativeSettingsWorkspaceRouter.ProjectSharingMenuState.Action = wantsSharing ? .share : .unshare
        guard !sharingActionInProgress, lookup.state(for: project.key).action == action,
              let host = linkedPhones, let router = settingsRouter, let services = deviceServices?.projects else { return }
        let isCurrent: @MainActor () -> Bool = {
            let order = chats.sidebarOrder.order
            guard projectSharingRequest == request, order.removing[project.key] == nil,
                  order.removed[project.key] == nil else { return false }
            return workspace.selectedChatProject?.key == project.key || order.known[project.key] != nil ||
                workspace.recentChats.contains { $0.project?.key == project.key }
        }
        guard isCurrent() else { return }
        sharingActionInProgress = true
        Task { @MainActor in
            defer { sharingActionInProgress = false }
            do {
                if wantsSharing {
                    guard let grantID = lookup.grantIDToShare(for: project.key) else { return }
                    try await router.enableSidebarProjectShare(for: project, grantID: grantID,
                        profileID: request.snapshot.profileID, projectServices: services, host: host, isCurrent: isCurrent)
                } else {
                    try await router.revokeFolderShares(for: project, profileID: request.snapshot.profileID,
                                                         projectServices: services, host: host, isCurrent: isCurrent)
                }
            } catch {
                if !workspace.isClosed, deviceServices?.profileID == request.snapshot.profileID,
                   deviceServices?.projects === services {
                    workspace.errorMessage = "Project sharing could not be changed. Review Linked Phones in Settings."
                }
            }
            sharingRefreshID = UUID()
        }
    }

    private func projectRow(_ group: NativeChatProjectGroup, expanded: Bool, isCurrent: Bool,
                            among siblings: [SidebarItem]) -> some View {
        let showsCurrentProject = isCurrent && !isViewingMac && !workspace.isRavenSelected && !showsDailyBrief &&
            workspace.destination != .memory
        return HStack(spacing: Spectrum.Space.xs) {
            Button {
                leaveMac()
                if group.threads.isEmpty {
                    closeDailyBrief()
                    workspace.openListedProject(group.project)
                } else if collapsedProjects.contains(group.id) {
                    collapsedProjects.remove(group.id)
                } else {
                    collapsedProjects.insert(group.id)
                }
            } label: {
                HStack(spacing: Spectrum.Space.sm) {
                    HStack(spacing: Spectrum.Space.sm) {
                        Image(systemName: showsCurrentProject ? "folder.fill" : "folder")
                            .frame(width: 14)
                            .foregroundStyle(showsCurrentProject ? Spectrum.accent : Spectrum.closedProject)
                        Text(group.project.displayName)
                            .fontWeight(showsCurrentProject ? .semibold : .regular)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .foregroundStyle(Spectrum.text)
                    .font(.system(size: Spectrum.TypeSize.control))
                    Spacer(minLength: 0)
                    // Without listed chats there is nothing to unfold; a click opens the Project.
                    if !group.threads.isEmpty {
                        Image(systemName: "chevron.right")
                            .font(.system(size: Spectrum.TypeSize.caption))
                            .foregroundStyle(Spectrum.secondary)
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                            .animation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion), value: expanded)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .accessibilityLabel("Project: \(group.project.displayName), This Mac")
            .accessibilityValue(showsCurrentProject
                ? (expanded ? "Current project, expanded" : "Current project, collapsed")
                : (expanded ? "Expanded" : "Collapsed"))
            .accessibilityIdentifier("sidebar.project.\(group.id)")
            .help("\(group.project.displayName)\n\(ProjectFileOrigin.thisMac.detail)")
            Button {
                leaveMac()
                closeDailyBrief()
                workspace.createChat(in: group.project)
            } label: {
                Image(systemName: "square.and.pencil")
                    .foregroundStyle(Spectrum.subtleText)
                    .frame(width: Spectrum.Metric.control, height: Spectrum.Metric.control)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(!workspace.canCreateChat || workspace.isSelectingChats)
            .accessibilityLabel("New chat in \(group.project.displayName)")
            .accessibilityIdentifier("sidebar.projectCompose.\(group.id)")
            .help("New chat in \(group.project.displayName)")
        }
        .padding(.horizontal, Spectrum.Space.sm)
        .frame(height: Spectrum.Metric.sidebarRow)
        .anchorPreference(key: SidebarLayoutBounds.self, value: .bounds) { ["project:" + group.id: $0] }
        .background {
            if showsCurrentProject && currentChatID == nil {
                RoundedRectangle(cornerRadius: Spectrum.Radius.md, style: .continuous)
                    .fill(Spectrum.selection)
                    .anchorPreference(key: SidebarLayoutBounds.self, value: .bounds) {
                        ["projectFill:" + group.id: $0]
                    }
            } else {
                RoundedRectangle(cornerRadius: Spectrum.Radius.md, style: .continuous)
                    .fill(hoveredProject == group.id ? Spectrum.interactive : Color.clear)
                    .animation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion), value: hoveredProject == group.id)
            }
        }
        .onHover { hovering in
            if hovering { hoveredProject = group.id }
            else if hoveredProject == group.id { hoveredProject = nil }
        }
        .contentShape(Rectangle())
        .contextMenu {
            Button("New chat in \(group.project.displayName)", systemImage: "square.and.pencil") {
                leaveMac()
                closeDailyBrief()
                workspace.createChat(in: group.project)
            }
            .disabled(!workspace.canCreateChat || workspace.isSelectingChats)
            if !isCurrent {
                Button("Open Project", systemImage: "folder") {
                    leaveMac()
                    workspace.openListedProject(group.project)
                }
                    .disabled(workspace.projects?.canChooseFolder != true || workspace.isSelectingChats)
            }
            Divider()
            projectSharingActions(group.project)
            moveActions(.project(group.id), among: siblings)
            if chats.usesFolderStorage {
                Button("Remove Project…", role: .destructive) { workspace.requestProjectRemoval(group.project) }
                    .disabled(!workspace.canRemoveProjects)
            }
        }
        .sidebarRowLayout()
        .sidebarReorderHandle(.project(group.id), among: siblings, in: reorder) {
            move(.project(group.id), to: $0.target, after: $0.after)
        }
    }

    private func sectionLabel(_ title: String, showsChatActions: Bool = false) -> some View {
        Text(title)
            .foregroundStyle(Spectrum.subtleText)
            .font(.system(size: Spectrum.TypeSize.control))
            .accessibilityAddTraits(.isHeader)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .trailing) {
                if showsChatActions {
                    chatSectionActions.offset(x: Spectrum.Space.xs)
                }
            }
            .padding(.horizontal, Spectrum.Space.sm)
            .padding(.top, Spectrum.Space.sm)
            .frame(height: Spectrum.Metric.sidebarSectionHeight)
            .sidebarRowLayout()
    }

    private var chatSectionActions: some View {
        Menu {
            if !workspace.showsArchivedChats {
                Button("Import chat…", systemImage: "square.and.arrow.down") { portability = .restore }
                    .disabled(!chats.canMutate)
            }
            if chats.usesFolderStorage {
                Button("Local Chat Trash…", systemImage: "trash") { showingLocalChatTrash = true }
                    .disabled(!chats.isReady)
                    .accessibilityIdentifier("chat.localTrash.open")
            }
        } label: {
            Image(systemName: "ellipsis")
                .foregroundStyle(Spectrum.subtleText)
                .frame(width: Spectrum.Metric.control, height: Spectrum.Metric.control)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: Spectrum.Metric.control, height: Spectrum.Metric.control)
        .foregroundStyle(Spectrum.subtleText)
        .accessibilityLabel("Chats")
        .accessibilityIdentifier("sidebar.chatLibraryActions")
        .help("Chats")
    }

    private var openFolderRow: some View {
        let canChooseFolder = workspace.projects?.canChooseFolder == true
        return Button {
            leaveMac()
            workspace.openProject()
        } label: {
            Label {
                Text("Open a Project")
                    .foregroundStyle(SidebarOpenFolderButtonStyle.titleColor)
            } icon: {
                Image(systemName: "folder.badge.plus")
                    .foregroundStyle(canChooseFolder ? Spectrum.accent : Spectrum.subtleText)
            }
            .font(.system(size: Spectrum.TypeSize.control))
            .padding(.horizontal, Spectrum.Space.sm)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: Spectrum.Metric.sidebarRow)
            .contentShape(Rectangle())
        }
        .buttonStyle(SidebarOpenFolderButtonStyle())
        .disabled(!canChooseFolder)
        .sidebarRowLayout()
    }

    private var selectionControls: some View {
        let selectedCount = workspace.selectedChatCount
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("\(selectedCount) selected").font(.headline).monospacedDigit()
                Spacer(minLength: 8)
                Button("Done") { workspace.endChatSelection() }
                    .buttonStyle(.borderless)
            }
            HStack(spacing: 12) {
                Button(workspace.chatSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? "Select all" : "Select results") { workspace.selectAllVisibleChats() }
                    .disabled(!workspace.canSelectChats || workspace.recentChats.isEmpty)
                Button("Clear") { workspace.clearChatSelection() }
                    .disabled(selectedCount == 0)
            }
            .buttonStyle(.borderless)
            Button(role: .destructive) { workspace.requestBulkChatDelete() } label: {
                Label(selectedCount == 0 ? "Select chats to delete" : "Delete selected…", systemImage: "trash")
                    .frame(maxWidth: .infinity, minHeight: 28)
            }
            .disabled(!workspace.canRequestBulkChatDelete)
            .accessibilityLabel(Text(verbatim: "Delete \(selectedCount) selected chats"))
        }
        .padding(12)
        .background(Spectrum.raised, in: RoundedRectangle(cornerRadius: 10))
        .padding(12)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Chat selection")
    }

    private var iconRail: some View {
        VStack(spacing: Spectrum.Space.sm) {
            if let openDailyBrief {
                railButton("Daily Brief", symbol: "house", selected: !isViewingMac && showsDailyBrief) {
                    leaveMac()
                    openDailyBrief()
                }
                    .accessibilityIdentifier("sidebar.rail.dailyBrief")
                    .anchorPreference(key: SidebarLayoutBounds.self, value: .bounds) { ["railFirst": $0] }
            }
            railButton("Chats", symbol: NavigationDestination.chat.symbol,
                       selected: !isViewingMac && !showsDailyBrief && !workspace.isRavenSelected && currentChatID == nil && workspace.destination == .chat) {
                leaveMac()
                closeDailyBrief()
                workspace.select(.chat)
            }
            .anchorPreference(key: SidebarLayoutBounds.self, value: .bounds) {
                openDailyBrief == nil ? ["railFirst": $0] : [:]
            }
            railButton(NavigationDestination.memory.title, symbol: NavigationDestination.memory.symbol,
                       selected: !isViewingMac && !showsDailyBrief && !workspace.isRavenSelected && workspace.destination == .memory) {
                leaveMac()
                closeDailyBrief()
                workspace.select(.memory)
            }
            Spacer(minLength: 0)
            if let updates, let ready = updates.readyPresentation, ready.build > dismissedUpdateBuild {
                NativeUpdateToolbarButton(updates: updates, ready: ready,
                    dismiss: { dismissedUpdateBuild = ready.build })
                    .anchorPreference(key: SidebarLayoutBounds.self, value: .bounds) { ["railUpdateReady": $0] }
            }
            Button { openWindow(id: FusionSettingsView.windowID) } label: {
                Image(systemName: "gearshape")
                    .frame(width: Spectrum.Metric.railControl, height: Spectrum.Metric.railControl)
                    .background(hoveredRail == "settings" ? Spectrum.interactive : Color.clear,
                                in: RoundedRectangle(cornerRadius: Spectrum.Radius.md, style: .continuous))
                    .animation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion), value: hoveredRail == "settings")
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .onHover { hoveredRail = $0 ? "settings" : (hoveredRail == "settings" ? nil : hoveredRail) }
            .accessibilityLabel("Settings")
            .help("Settings")
            .anchorPreference(key: SidebarLayoutBounds.self, value: .bounds) { ["railSettings": $0] }
            SidebarAccountStatusView(presentation: accountStatus, compact: true)
                .anchorPreference(key: SidebarLayoutBounds.self, value: .bounds) { ["footer": $0] }
        }
        .padding(.top, (Spectrum.Metric.sidebarHeaderHeight - Spectrum.Metric.railControl) / 2)
        .padding(.bottom, Spectrum.Space.sm)
        .frame(width: Spectrum.Metric.iconRailWidth)
        .overlay(alignment: .top) {
            NativeTitlebarProbe(appliedPadding: topPadding) { appliedPadding, offset in
                guard abs(topPadding - appliedPadding) < 0.5 else { return }
                let adjusted = min(max(appliedPadding + offset, 0), Spectrum.Metric.titlebar * 2)
                if abs(topPadding - adjusted) > 0.5 { topPadding = adjusted }
            }
            .frame(width: 1, height: 1)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .padding(.top, topPadding)
    }

    private func railButton(_ title: String, symbol: String, selected: Bool,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 18))
                .frame(width: Spectrum.Metric.railControl, height: Spectrum.Metric.railControl)
                .background(selected ? Spectrum.selection : (hoveredRail == title ? Spectrum.interactive : Color.clear),
                            in: RoundedRectangle(cornerRadius: Spectrum.Radius.md, style: .continuous))
                .animation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion), value: selected)
                .animation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion), value: hoveredRail == title)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .onHover { hoveredRail = $0 ? title : (hoveredRail == title ? nil : hoveredRail) }
        .accessibilityLabel(title)
        .accessibilityValue(selected ? "Current page" : "")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(title)
    }

    private func chatList(_ rows: SidebarRows) -> some View {
        let pinned = rows.pinned
        let unpinned = rows.unpinned
        let canReorder = canReorder(rows)
        // On macOS the SwiftUI List uses an outline view. Its row-height delegate
        // can reenter AppKit's own update while the sidebar is being read via AX.
        return ScrollView {
            // Keep offscreen chats in the accessibility tree so a reader can bring them into view.
            VStack(alignment: .leading, spacing: 0) {
                if !pinned.isEmpty {
                    sectionLabel("Pinned")
                    chatRows(pinned, canReorder: canReorder)
                }
                if !rows.showsArchivedChats {
                    sectionLabel("Projects")
                    openFolderRow
                    let groups = rows.projectGroups
                    let siblings = canReorder ? groups.map { SidebarItem.project($0.id) } : []
                    ForEach(groups) { group in
                        let expanded = !rows.collapsedProjects.contains(group.id)
                        VStack(alignment: .leading, spacing: 0) {
                            projectRow(group, expanded: expanded, isCurrent: rows.selectedProject?.key == group.id,
                                       among: siblings)
                            if expanded {
                                chatRows(group.threads, canReorder: canReorder)
                                    .padding(.leading, 22)
                            }
                        }
                        .sidebarReorderFrame(.project(group.id), in: reorder)
                    }
                }
#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
                if !rows.showsArchivedChats, let client = macLinks?.client, let macDestination {
                    NativeMacLinkedSidebarSection(client: client,
                        selection: Binding(get: {
                            if case .chat(let id)? = macDestination.wrappedValue { return id }
                            return nil
                        }, set: { id in
                            macDestination.wrappedValue = id.map(NativeMacWorkspaceDestination.chat)
                        }),
                        openChat: { id in
                            closeDailyBrief()
                            macDestination.wrappedValue = .chat(id)
                        },
                        onNewChat: { projectID in
                            guard client.actions.contains(.newChat) else { return }
                            closeDailyBrief()
                            macDestination.wrappedValue = .newChat(projectID)
                        },
                        selectedNewProjectID: {
                            guard client.actions.contains(.newChat) else { return nil }
                            if case .newChat(let id)? = macDestination.wrappedValue { return id }
                            return nil
                        }(), peerName: macLinks?.peerName, onNewProjectlessChat: {
                            guard client.canStartProjectlessChat else { return }
                            closeDailyBrief()
                            macDestination.wrappedValue = .newProjectlessChat
                        })
                        .padding(.top, Spectrum.Space.sm)
                }
#endif
                if rows.showsArchivedChats {
                    HStack(spacing: Spectrum.Space.sm) {
                        Button("Back", systemImage: "chevron.left") { workspace.toggleArchivedChats() }
                            .buttonStyle(.plain)
                            .disabled(!workspace.canShowArchivedChats)
                            .accessibilityIdentifier("sidebar.archived.back")
                        Text("Archived")
                            .foregroundStyle(Spectrum.subtleText)
                            .accessibilityAddTraits(.isHeader)
                        Spacer()
                        if chats.usesFolderStorage { chatSectionActions }
                    }
                    .font(.system(size: Spectrum.TypeSize.control))
                    .padding(.horizontal, Spectrum.Space.sm)
                    .frame(height: Spectrum.Metric.sidebarSectionHeight)
                    .sidebarRowLayout()
                } else {
                    sectionLabel("Chats", showsChatActions: true)
                }
                if rows.isSearching {
                    Label("Searching archived messages…", systemImage: "magnifyingglass")
                        .font(.caption).foregroundStyle(Spectrum.secondary)
                        .sidebarRowLayout()
                }
                if let issue = rows.searchIssue {
                    Text("Archived message search is unavailable. \(issue)")
                        .font(.caption).foregroundStyle(Spectrum.secondary)
                        .sidebarRowLayout()
                }
                if rows.showsNoMatches {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("No matching chats").font(.callout.weight(.medium))
                        Text("Try another search or clear the filter.")
                            .font(.caption).foregroundStyle(Spectrum.secondary)
                        Button("Clear search") { workspace.chatSearchQuery = "" }
                            .buttonStyle(.borderless)
                    }
                    .padding(.vertical, Spectrum.Space.sm)
                    .sidebarRowLayout()
                }
                if rows.showsArchivedChats {
                    chatRows(rows.threads, canReorder: false)
                    if rows.threads.isEmpty && !rows.hasSearchQuery {
                        Text("No archived chats").font(.caption).foregroundStyle(Spectrum.secondary)
                            .sidebarRowLayout()
                    }
                } else {
                    chatRows(unpinned.filter { $0.project == nil }, canReorder: canReorder)
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .coordinateSpace(.named(SidebarReorder.space))
            .overlay(alignment: .topLeading) { SidebarLandingLine(reorder: reorder) }
            .background { SidebarScrollProbe(reorder: reorder).accessibilityHidden(true) }
            .padding(.horizontal, Spectrum.Space.sm)
        }
        .background(Spectrum.sidebar)
        .accessibilityLabel("Workspace navigation")
    }

    var body: some View {
        let _ = chats.generation
        let archivedSearchKey = workspace.archivedChatSearchKey
        let sharingRequest = projectSharingRequest
        HStack(spacing: 0) {
            iconRail
            VStack(spacing: 0) {
                sidebarHeader
                    .transformAnchorPreference(key: SidebarLayoutBounds.self, value: .bounds) {
                        values, anchor in values["header"] = anchor
                    }
                if !workspace.showsArchivedChats, workspace.canUndoRecentlyArchivedChat,
                   let archive = workspace.recentChatArchive {
                    HStack(spacing: Spectrum.Space.xs) {
                        Text("Chat archived.")
                        Button("Undo") { workspace.undoRecentlyArchivedChat(archive.id) }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("sidebar.chat.archiveUndo")
                    }
                    .font(.caption)
                    .foregroundStyle(Spectrum.secondary)
                    .sidebarRowLayout()
                }
                chatList(rowUpdates.displayed)
                    .onChange(of: requestedRows, initial: true) { _, rows in
                        rowUpdates.schedule(rows)
                        if let rename = workspace.pendingChatRename,
                           !rows.threads.contains(where: { $0.id == rename.threadID }) {
                            workspace.cancelChatRename(rename.id)
                        }
                    }
                    .transformAnchorPreference(key: SidebarLayoutBounds.self, value: .bounds) { values, anchor in
                        values["list"] = anchor
                    }
                if workspace.isSelectingChats { selectionControls }
            }
            .background {
                UnevenRoundedRectangle(topLeadingRadius: Spectrum.Radius.md)
                    .fill(Spectrum.sidebar)
                    .anchorPreference(key: SidebarLayoutBounds.self, value: .bounds) { ["card": $0] }
            }
            .overlay(alignment: .leading) {
                Spectrum.railSidebarSeparator
                    .frame(width: 1 / displayScale)
                    .padding(.top, Spectrum.Radius.md)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .padding(.top, topPadding)
        }
        .background(Spectrum.rail)
        .sheet(item: $portability) { request in
            ChatPortabilityView(request: request) { id in selectChat(id) }
        }
        .sheet(isPresented: $showingLocalChatTrash) {
            NativeLocalChatTrashView(chats: chats)
        }
        .onChange(of: chats.generation) { _, _ in workspace.reconcileChatSelection() }
        .onChange(of: currentChatID, initial: true) { _, chatID in
            if let chatID, let project = chats.thread(id: chatID)?.project {
                collapsedProjects.remove(project.key)
            }
        }
        .onChange(of: collapsedProjects) { _, collapsed in
            if let rename = workspace.pendingChatRename,
               let project = chats.thread(id: rename.threadID)?.project,
               collapsed.contains(project.key) {
                workspace.cancelChatRename(rename.id)
            }
        }
        .onChange(of: workspace.pendingChatRename?.id, initial: true) { _, _ in
            revealPendingChatRename()
        }
        .task(id: archivedSearchKey) {
            await workspace.searchArchivedChats(key: archivedSearchKey)
        }
        .task(id: sharingRequest) {
            await loadProjectSharingMenu(for: sharingRequest)
        }
        .confirmationDialog(workspace.pendingProjectRemoval?.title ?? "Remove Project?",
                            isPresented: $workspace.isConfirmingProjectRemoval,
                            titleVisibility: .visible, presenting: workspace.pendingProjectRemoval) { intent in
            Button("Remove Project", role: .destructive) { workspace.confirmProjectRemoval(intent.id) }
            Button("Cancel", role: .cancel) { workspace.cancelProjectRemoval(intent.id) }
        } message: { intent in
            Text(intent.message(syncsChats: chatSync?.enabled == true))
        }
        .confirmationDialog(chats.deletesChatsToTrash ? "Move chat to Trash?" : "Delete chat?",
                            isPresented: $workspace.isConfirmingChatDelete,
                            titleVisibility: .visible, presenting: workspace.pendingChatDelete) { intent in
            Button(chats.deletesChatsToTrash ? "Move to Trash" : "Delete Chat", role: .destructive) {
                workspace.confirmChatDelete(intent.id)
            }
            Button("Cancel", role: .cancel) { workspace.cancelChatDelete(intent.id) }
        } message: { intent in
            Text(SidebarChatDeletionCopy.singleMessage(title: intent.title, recoverable: chats.deletesChatsToTrash))
        }
        .confirmationDialog(chats.deletesChatsToTrash ? "Move selected chats to Trash?" : "Delete selected chats?",
                            isPresented: $workspace.isConfirmingBulkChatDelete,
                            titleVisibility: .visible, presenting: workspace.pendingBulkChatDelete) { intent in
            Button(chats.deletesChatsToTrash ? "Move to Trash" :
                    "Delete \(intent.count) \(intent.count == 1 ? "Chat" : "Chats")", role: .destructive) {
                workspace.confirmBulkChatDelete(intent.id)
            }
            Button("Cancel", role: .cancel) { workspace.cancelBulkChatDelete(intent.id) }
        } message: { intent in
            let noun = intent.count == 1 ? "chat" : "chats"
            if chats.deletesChatsToTrash {
                Text("\(SidebarChatDeletionCopy.recoverable) Any active responses in the selected chats will be stopped.")
            } else {
                Text("This permanently deletes \(intent.count) selected \(noun) and their local messages. Any active responses in those chats will be stopped. Projects, folders, and files will not be deleted. This can’t be undone.")
            }
        }
    }
}

private struct SidebarChatAccessibility: NSViewRepresentable {
    let label: String
    let isCurrent: Bool
    let help: String
    let select: () -> Void

    func makeNSView(context: Context) -> ChatButton { ChatButton() }

    func updateNSView(_ view: ChatButton, context: Context) {
        view.setAccessibilityLabel(label)
        view.setAccessibilityValue(isCurrent ? "Current chat" : "")
        view.setAccessibilitySelected(isCurrent)
        view.setAccessibilityHelp(help)
        view.select = select
    }

    final class ChatButton: NSView {
        private static let scrollAction = NSAccessibility.Action("AXScrollToVisible")
        var select: () -> Void = {}

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func isAccessibilityElement() -> Bool { true }
        override func accessibilityRole() -> NSAccessibility.Role? { .button }
        override func accessibilityPerformPress() -> Bool {
            select()
            return true
        }

        override func accessibilityActionNames() -> [NSAccessibility.Action] {
            [.press, Self.scrollAction]
        }

        override func accessibilityPerformAction(_ action: NSAccessibility.Action) {
            switch action {
            case .press:
                _ = accessibilityPerformPress()
            case Self.scrollAction:
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    _ = scrollToVisible(bounds)
                }
            default:
                break
            }
        }
    }
}

struct SidebarOpenFolderButtonStyle: ButtonStyle {
    static let titleColor = Spectrum.text

    func makeBody(configuration: Configuration) -> some View {
        Target(configuration: configuration)
    }

    private struct Target: View {
        let configuration: Configuration
        @Environment(\.fusionReduceMotion) private var reduceMotion
        @State private var isHovered = false

        var body: some View {
            configuration.label
                .background((isHovered || configuration.isPressed) ? Spectrum.interactive : Color.clear,
                            in: RoundedRectangle(cornerRadius: Spectrum.Radius.md, style: .continuous))
                .animation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion), value: isHovered)
                .animation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion), value: configuration.isPressed)
                .onHover { isHovered = $0 }
        }
    }
}

extension View {
    func sidebarRowLayout() -> some View {
        frame(maxWidth: .infinity, minHeight: Spectrum.Metric.sidebarRow, alignment: .leading)
            .padding(.vertical, 1)
    }
}

struct NativeTitlebarProbe: NSViewRepresentable {
    let appliedPadding: CGFloat
    var includesFullscreenChrome = false
    let onOffset: (CGFloat, CGFloat) -> Void

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.includesFullscreenChrome = includesFullscreenChrome
        return view
    }
    func updateNSView(_ view: ProbeView, context: Context) {
        view.appliedPadding = appliedPadding
        view.onOffset = onOffset
        view.schedule()
    }
    static func dismantleNSView(_ view: ProbeView, coordinator: ()) { view.stop() }

    @MainActor final class ProbeView: NSView {
        var appliedPadding: CGFloat = 0
        var includesFullscreenChrome = false
        var onOffset: ((CGFloat, CGFloat) -> Void)?
        private var scheduled = false
        private var observers: [NSObjectProtocol] = []

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            if let window {
                var names = [NSWindow.didResizeNotification, NSWindow.didUpdateNotification]
                if includesFullscreenChrome {
                    names += [NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification]
                }
                for name in names {
                    observers.append(NotificationCenter.default.addObserver(forName: name, object: window,
                        queue: .main) { [weak self] _ in
                        MainActor.assumeIsolated { self?.schedule() }
                    })
                }
            }
            schedule()
        }
        override func layout() { super.layout(); schedule() }

        func stop() {
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
            observers.removeAll()
        }

        func schedule() {
            guard !scheduled else { return }
            scheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.scheduled = false
                guard let window = self.window else { return }
                let probeTop = self.convert(self.bounds, to: nil).maxY
                var boundary = window.contentLayoutRect.maxY
                // AppKit can put the full-screen title bar in a separate window.
                if self.includesFullscreenChrome, window.styleMask.contains(.fullScreen),
                   let chrome = window.standardWindowButton(.closeButton)?.window,
                   chrome !== window, chrome.isVisible {
                    boundary = min(boundary, window.convertFromScreen(chrome.frame).minY)
                }
                self.onOffset?(self.appliedPadding, probeTop - boundary)
            }
        }
    }
}
