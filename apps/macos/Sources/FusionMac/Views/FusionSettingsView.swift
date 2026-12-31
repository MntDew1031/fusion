import AppKit
import FusionCore
import SwiftUI
import UserNotifications

enum NativeSettingsTab: String, CaseIterable {
    static let storageKey = "fusion.native.settingsTab"
    case models, usage, account, agentAccess, skills, extensions, folderAccess, terminal, connectedServers, notifications, diagnostics, general

    static var availableTabs: [Self] {
#if FUSION_CUSTOM_CATALOG_QA_PROFILE
        [.models, .general]
#else
        allCases
#endif
    }

    var title: String {
        switch self {
        case .models: "Models"
        case .usage: "Usage"
        case .account: "Account"
        case .agentAccess: "Agent Access"
        case .general: "General"
        case .skills: "Skills"
        case .extensions: "Extensions"
        case .folderAccess: "Folder Access"
        case .terminal: "Terminal"
        case .connectedServers: "Connected servers"
        case .notifications: "Notifications"
        case .diagnostics: "Diagnostics"
        }
    }
}

struct FusionSettingsView: View {
    static let windowID = "fusion-settings"
    static let windowTitle = "Fusion Settings"
    static let defaultWidth: CGFloat = 720
    static let defaultHeight: CGFloat = 560
    var browserProfileID: String? = nil
    var modelUsage: NativeModelUsageStore? = nil
    var extensions: NativeExtensionsStore? = nil
    var chats: NativeChatLibraryService? = nil
    var sshStore: NativeSSHStore? = nil
    var rejectionDiagnostics: NativeClaudeWorkspaceRejectionStore = .shared
    var notificationStatus: @MainActor () async -> UNAuthorizationStatus? = {
#if FUSION_QA_PROFILE
        return nil
#else
        guard Bundle.main.bundleURL.pathExtension == "app" else { return nil }
        return await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
#endif
    }
    var requestNotificationAuthorization: @MainActor () async -> Void = {
#if !FUSION_QA_PROFILE
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound])
#endif
    }

    @AppStorage("fusion.native.monospacedComposer") private var monospacedComposer = false
    @AppStorage("fusion.homeBrief.enabled") private var homeBriefEnabled = false
    @AppStorage(ChatThinkingView.defaultExpansionKey) private var expandsChatReasoning = false
    @AppStorage(NativeAppearance.storageKey) private var appearance = NativeAppearance.system
    @AppStorage(NativeAppIcon.storageKey) private var appIcon = NativeAppIcon.galaxy
    @AppStorage(NativeSettingsTab.storageKey) private var selectedTab = NativeSettingsTab.models
    @State var settingsFilter = ""
    @State var reveal = NativeSettingsReveal()
    @State private var approvalSettings = NativeAgentApprovalSettings.shared
    @State private var showingKeyboardShortcuts = false
    @State private var titlebarInset: CGFloat = 0
    @Environment(NativeSettingsWorkspaceRouter.self) private var workspaceRouter: NativeSettingsWorkspaceRouter?
    @Environment(NativeUpdateController.self) private var updates: NativeUpdateController?
    @Environment(NativeRavenController.self) private var ravenController: NativeRavenController?

    private var ravenVisibilityEnabled: Bool { ravenController?.ravenVisibilityEnabled == true }

    var body: some View {
        settingsContent.background { SettingsWindowBackground(filter: $settingsFilter).frame(width: 0, height: 0) }
            .onDisappear { workspaceRouter?.clearModelLimitsRequest() }
    }

    /// Projects that have a chat, and the open one.
    private var skillProjects: [NativeChatProjectReference] {
        let open = [workspaceRouter?.extensionProject].compactMap { $0 }
        return chats?.skillProjects(including: open) ?? open
    }

    private var visibleTab: NativeSettingsTab {
        NativeSettingsTab.availableTabs.contains(selectedTab) ? selectedTab : .models
    }

    private var settingsContent: some View {
        HStack(alignment: .top, spacing: 0) {
            SettingsNavigation(selection: visibleTab, filter: $settingsFilter, includeRavenSettings: ravenVisibilityEnabled) { tab, setting in
                selectedTab = tab
                if let setting { reveal.show(setting) } else { reveal.clear() }
            }
            Rectangle()
                .fill(Spectrum.separator)
                .frame(width: 1)
                .accessibilityHidden(true)
            ScrollViewReader { page in
                VStack(spacing: 0) {
                    if let missing = reveal.missing { missingSetting(missing) }
                    selectedContent
                        .contentMargins(.horizontal, Spectrum.Space.lg, for: .scrollContent)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
                .environment(reveal)
                .task(id: reveal.request) {
                    guard let request = reveal.request else { return }
                    await reveal.perform(request) { setting in
                        page.scrollTo(setting, anchor: setting.tab == .diagnostics ? .top : .center)
                    }
                }
            }
        }
        .padding(.top, titlebarInset)
        .frame(minWidth: Self.defaultWidth, minHeight: Self.defaultHeight, alignment: .top)
        .overlay(alignment: .top) {
            NativeTitlebarProbe(appliedPadding: 0, includesFullscreenChrome: true) { _, offset in
                let inset = max(0, offset)
                if abs(inset - titlebarInset) > 0.5 { titlebarInset = inset }
            }
            .frame(width: 1, height: 1)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .navigationTitle(Self.windowTitle)
        .toolbarBackground(.hidden, for: .windowToolbar)
        .onChange(of: workspaceRouter?.requestedSettingsTab, initial: true) { _, _ in
            if let tab = workspaceRouter?.consumeSettingsTab(), NativeSettingsTab.availableTabs.contains(tab) {
                settingsFilter = ""
                reveal.clear()
                selectedTab = tab
                if tab == .models, workspaceRouter?.modelLimitsRequestID != nil { reveal.show(.chatLimits) }
            }
        }
        .onChange(of: workspaceRouter?.modelLimitsRequestID, initial: true) { _, requestID in
            if requestID != nil { reveal.show(.chatLimits) }
        }
        .onChange(of: ravenVisibilityEnabled) { _, isEnabled in
            if !isEnabled, reveal.request?.setting.requiresVisibleRaven == true { reveal.clear() }
        }
        .onChange(of: appIcon) { _, _ in NativeAppIcon.applyCurrent() }
        .onChange(of: appearance) { _, _ in NativeAppIcon.applyCurrent() }
    }

    private func missingSetting(_ setting: NativeSetting) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Spectrum.Space.sm) {
            Text(setting.requirement ?? "“\(setting.title)” is not available right now.")
                .font(.callout)
                .foregroundStyle(Spectrum.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("settings.search.missing")
            Spacer(minLength: Spectrum.Space.sm)
            Button("Dismiss", systemImage: "xmark") { reveal.clear() }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Dismiss")
        }
        .padding(.horizontal, Spectrum.Space.lg)
        .padding(.vertical, Spectrum.Space.sm)
        .background(Spectrum.raised)
    }

    @ViewBuilder private var selectedContent: some View {
        switch visibleTab {
        case .models:
#if FUSION_CUSTOM_CATALOG_QA_PROFILE
            ModelsSettingsView(showsSubscriptionAccounts: false, modelUsage: modelUsage)
#else
            ModelsSettingsView(modelUsage: modelUsage)
#if !FUSION_QA_PROFILE
                .task { await NativeVendorProgramSettings.shared.prepareOnce() }
#endif
#endif
#if FUSION_CUSTOM_CATALOG_QA_PROFILE
        case .usage, .account, .agentAccess, .skills, .extensions, .folderAccess, .terminal, .connectedServers, .notifications, .diagnostics:
            EmptyView()
#else
        case .usage:
            if let modelUsage { NativeUsageSettingsView(store: modelUsage) }
            else { Text("Usage is unavailable while your local profile loads.").padding() }
        case .account:
            NativeAccountSettingsView()
        case .agentAccess:
            Form {
                Section {
                    NativeAgentApprovalPicker(mode: approvalSettings.mode, fullAccessAvailable: false,
                                              unavailableReason: "Turn on Full access individually in each chat.") { next in
                        guard next != .fullAccess else { return }
                        approvalSettings.setMode(next)
                    }
                    .settingsAnchor(.approval)
                } footer: { Text("Default for new chats.") }
            }
            .formStyle(.grouped)
        case .skills:
            NativeSkillsSettingsView(store: extensions, projects: skillProjects,
                createInChat: workspaceRouter?.canCreateSkillInChat == true ? { workspaceRouter?.createSkillInChat($0) } : nil)
        case .extensions:
            NativeExtensionsSettingsView(store: extensions, project: workspaceRouter?.extensionProject)
        case .folderAccess:
            Form {
                Section("Folder access") {
                    if workspaceRouter?.folderRemovalWasCancelled == true {
                        Text("Folder removal was canceled when you switched workspaces.")
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("settings.folderAccess.removalCancelled")
                    }
                    if let workspace = workspaceRouter?.folderAccessWorkspace {
                        FolderAccessContent(workspace: workspace,
                            addFolder: { _ = workspaceRouter?.addFolderFromSettings(for: workspace) },
                            remove: { _ = workspaceRouter?.removeFolderFromSettings($0, for: workspace) },
                            confirmRemove: { _ = workspaceRouter?.confirmFolderRemovalFromSettings($0, for: workspace) },
                            cancelRemove: { workspaceRouter?.cancelFolderRemovalFromSettings($0, for: workspace) })
                            .id(ObjectIdentifier(workspace))
                            .settingsAnchor(.folderAccess)
                    } else {
                        Text("Open a workspace window to review saved folder permissions.")
                            .foregroundStyle(.secondary)
                            .settingsAnchor(.folderAccess)
                    }
                }
            }
            .formStyle(.grouped)
        case .terminal:
            NativeTerminalSettingsView()
        case .connectedServers:
            NativeSSHHostsSheet(store: sshStore ?? .shared)
        case .notifications:
            NativeNotificationsSettingsView(readStatus: notificationStatus,
                requestAuthorization: requestNotificationAuthorization)
        case .diagnostics:
            NativeDiagnosticsSettingsView(store: rejectionDiagnostics)
#endif
        case .general:
            Form {
                Section("Appearance") {
                    Picker("Appearance", selection: $appearance) {
                        ForEach(NativeAppearance.allCases) { appearance in
                            Text(appearance.title).tag(appearance)
                        }
                    }
                    .help("System follows the appearance selected in macOS Settings.")
                    .settingsAnchor(.appearance)
                    NativeAccentColorPicker()
                    Toggle("Use monospaced composer text", isOn: $monospacedComposer)
                        .settingsAnchor(.monospacedComposer)
                }
                Section("Chat") {
                    Toggle("Expand reasoning by default", isOn: $expandsChatReasoning)
                        .settingsAnchor(.reasoning)
                }
                Section {
                    Toggle("Show Raven", isOn: Binding(
                        get: { ravenVisibilityEnabled },
                        set: { ravenController?.ravenVisibilityEnabled = $0 }
                    ))
                    .toggleStyle(.switch)
                    .disabled(ravenController == nil)
                    .accessibilityIdentifier("settings.general.showRaven")
                    .settingsAnchor(.showRaven)
                } footer: {
                    Text("Shows Raven and Home on this Mac. Raven keeps running when they are hidden.")
                }
                if ravenVisibilityEnabled {
                    Section("Home") {
                        Toggle("Daily Brief", isOn: $homeBriefEnabled)
                            .accessibilityIdentifier("settings.general.homeBrief.enabled")
                            .settingsAnchor(.homeBrief)
                        Text("Shows Home on this Mac. Turning it off leaves server schedules as they are.")
                            .foregroundStyle(.secondary)
                    }
                }
                Section("Keyboard shortcuts") {
                    Button(showingKeyboardShortcuts ? "Hide keyboard shortcuts" : "Show keyboard shortcuts") {
                        showingKeyboardShortcuts.toggle()
                    }
                    .accessibilityIdentifier("settings.general.keyboardShortcuts.toggle")
                    .settingsAnchor(.keyboardShortcuts)
                    if showingKeyboardShortcuts {
                        Text("Shortcuts act on the focused chat or workspace. Unavailable actions stay disabled.")
                            .foregroundStyle(.secondary)
                        shortcutGuideRow("Send message", keys: "\(WorkspaceShortcut.composerSend.hint) in composer · \(WorkspaceShortcut.send.hint) in focused chat",
                                         id: "send")
                        shortcutGuideRow("New line", keys: "\(WorkspaceShortcut.composerNewline.hint) in composer", id: "newline")
                        shortcutGuideRow("Command Deck", keys: WorkspaceShortcut.commandDeck.hint, id: "commandDeck")
                        shortcutGuideRow("Save current file", keys: WorkspaceShortcut.save.hint, id: "save")
                        shortcutGuideRow("New chat", keys: WorkspaceShortcut.newChat.hint, id: "newChat")
                        shortcutGuideRow("Ask in Side Chat", keys: WorkspaceShortcut.sideChat.hint, id: "sideChat")
                        shortcutGuideRow("Open project", keys: WorkspaceShortcut.openProject.hint, id: "openProject")
                        shortcutGuideRow("Quick Open", keys: WorkspaceShortcut.quickOpen.hint, id: "quickOpen")
                        shortcutGuideRow("Find in document", keys: WorkspaceShortcut.find.hint, id: "find")
                        shortcutGuideRow("Go to line", keys: WorkspaceShortcut.goToLine.hint, id: "goToLine")
                        shortcutGuideRow("Focus next pane", keys: WorkspaceShortcut.nextPane.hint, id: "nextPane")
                        shortcutGuideRow("Focus previous pane", keys: WorkspaceShortcut.previousPane.hint, id: "previousPane")
                        shortcutGuideRow("Choose model", keys: WorkspaceShortcut.chooseModel.hint, id: "chooseModel")
                        shortcutGuideRow("Open project tools", keys: WorkspaceShortcut.projectTools.hint, id: "projectTools")
                        shortcutGuideRow("Previous node in Galaxy", keys: WorkspaceShortcut.galaxyPrevious.hint, id: "galaxyPrevious")
                        shortcutGuideRow("Next node in Galaxy", keys: WorkspaceShortcut.galaxyNext.hint, id: "galaxyNext")
                    }
                }
                NativeSettingSection("App icon", .appIcon) {
                    NativeAppIconPicker(selection: $appIcon)
                    Text("Finder always shows Galaxy; Drops changes the running Dock icon.")
                        .foregroundStyle(.secondary)
                }
#if !FUSION_CUSTOM_CATALOG_QA_PROFILE
                Section("Browser") {
                    if let browserProfileID {
                        BrowserSettingsView(profileID: browserProfileID)
                    } else {
                        Text("Browser settings are available when the local profile is open.")
                            .foregroundStyle(.secondary)
                    }
                }
#endif
                Section("Native workspaces") {
                    Text("Each window owns its panes, drafts and selected folder. Opening a project lets its chats read, edit and run commands in that folder.")
                        .foregroundStyle(.secondary)
                    Text("Your approval mode controls when Fusion asks before acting. Reconnect a saved folder if macOS access is lost. Configure model connections in Models.")
                        .foregroundStyle(.secondary)
                }
                if let updates { NativeUpdatesSettingsSection(updates: updates) }
            }
            .formStyle(.grouped)
        }
    }

    private func shortcutGuideRow(_ title: String, keys: String, id: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
            Spacer(minLength: 12)
            Text(keys).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title), \(keys)")
        .accessibilityIdentifier("settings.general.keyboardShortcuts.\(id)")
    }
}

struct NativeUpdatesSettingsSection: View {
    @Bindable var updates: NativeUpdateController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showingNotes = false
    @State private var confirmingBeta = false

    var body: some View {
        Section("Updates") {
            LabeledContent("Installed") {
                Text("Fusion \(updates.installedVersion) · \(updates.profileTitle)")
                    .foregroundStyle(Spectrum.secondary)
            }
            .accessibilityIdentifier("fusion.update.settings.installedProfile")
            profilePicker.settingsAnchor(.updateProfile)
            Text("Last checked: \(updates.lastCheck?.formatted(date: .abbreviated, time: .shortened) ?? "Never")")
                .foregroundStyle(.secondary)
            Toggle("Check for updates automatically", isOn: $updates.checksAutomatically)
                .settingsAnchor(.automaticUpdates)
            HStack {
                Button("Check now") { Task { await updates.checkNow() } }
                    .disabled(updates.isChecking || updates.isRestartPending ||
                              (updates.profile != .stable && !updates.isProfileAvailable(updates.profile)))
                if updates.readyPresentation != nil {
                    Button("Update") { updates.restartToUpdate() }
                        .buttonStyle(.borderedProminent)
                        .tint(Spectrum.updateButton)
                        .disabled(!updates.canRestartToUpdate)
                        .accessibilityIdentifier("fusion.update.settings.restart")
                }
                if let progress = updates.downloadProgress {
                    ProgressView(value: Double(progress.receivedBytes), total: Double(progress.totalBytes)) {
                        Text(progress.label)
                    }
                    .controlSize(.small)
                    .accessibilityIdentifier("fusion.update.settings.progress")
                    Button("Cancel download") { updates.cancelDownload() }
                        .accessibilityIdentifier("fusion.update.settings.cancel")
                } else if let progress = updates.checkProgress {
                    ProgressView(progress.label)
                        .controlSize(.small)
                        .accessibilityIdentifier("fusion.update.settings.progress")
                }
            }
            .settingsAnchor(.checkForUpdates)
            if let status = updates.status {
                updateNotice(dismiss: updates.dismissStatus) {
                    Text(status)
                        .foregroundStyle(.secondary)
                        .contentTransition(.opacity)
                        .animation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion), value: status)
                        .accessibilityIdentifier("fusion.update.settings.status")
                }
            }
            if let problem = updates.updateProblem {
                updateNotice(dismiss: updates.dismissUpdateProblem) {
                    NativeUpdateProblemLabel(problem: problem)
                }
            }
            if let available = updates.availablePresentation {
                updateNotice(dismiss: updates.dismissAvailableUpdate) {
                    VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
                        Text(available.title)
                            .accessibilityIdentifier("fusion.update.settings.available")
                        if !available.notes.isEmpty {
                            Text(verbatim: available.notes)
                                .foregroundStyle(.secondary)
                                .accessibilityIdentifier("fusion.update.settings.notes")
                        }
                    }
                }
            }
            if let version = updates.readyVersion {
                Text("Update available: Fusion \(version)")
                    .accessibilityIdentifier("fusion.update.settings.ready")
                Button("Release notes") { showingNotes = true }
            }
        }
        .alert("Switch to Beta?", isPresented: $confirmingBeta) {
            Button("Cancel", role: .cancel) {}
            Button("Switch to Beta") { Task { await updates.selectProfile(.beta, confirmingBeta: true) } }
        } message: {
            Text("Beta may have bugs and uses your real chats. Switching back won’t undo an installed update.")
        }
        .onChange(of: updates.profile) { _, _ in showingNotes = false }
        .sheet(isPresented: $showingNotes) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Fusion \(updates.readyVersion ?? "") release notes").font(.headline)
                ScrollView {
                    Text(verbatim: updates.releaseNotes ?? "")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                Button("Done") { showingNotes = false }
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .padding()
            .frame(minWidth: 420, minHeight: 260)
        }
    }

    private var profilePicker: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
            LabeledContent("Update Profile") {
                Menu(updates.profileTitle) {
                    ForEach(updates.offeredProfiles, id: \.self) { profile in
                        Button {
                            if profile == .beta && updates.needsBetaConfirmation && updates.profile != .beta {
                                confirmingBeta = true
                            } else {
                                Task { await updates.selectProfile(profile) }
                            }
                        } label: {
                            if profile == updates.profile {
                                Label(profile.title, systemImage: "checkmark")
                            } else {
                                Text(profile.title)
                            }
                        }
                        .disabled(!updates.isProfileAvailable(profile))
                        .help(profile.summary)
                        .accessibilityIdentifier("fusion.update.settings.profile.\(profile.rawValue)")
                    }
                }
                .disabled(!updates.canSwitchProfiles)
                .accessibilityLabel("Update Profile")
                .accessibilityValue(updates.profileTitle)
                .accessibilityIdentifier("fusion.update.settings.profile")
            }
            Text(updates.profileSummary)
                .foregroundStyle(Spectrum.secondary)
                .font(.callout)
            if !updates.isProfileAvailable(.beta) {
                Text("Beta is unavailable because this build has no Beta feed.")
                    .foregroundStyle(Spectrum.secondary)
                    .font(.callout)
                    .accessibilityIdentifier("fusion.update.settings.betaUnavailable")
            }
        }
    }

    private func updateNotice<Content: View>(dismiss: @escaping () -> Void,
                                            @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .top, spacing: Spectrum.Space.sm) {
            content()
            Spacer(minLength: Spectrum.Space.sm)
            Button("Dismiss update notice", systemImage: "xmark", action: dismiss)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Dismiss")
        }
    }
}

private struct NativeNotificationsSettingsView: View {
    let readStatus: @MainActor () async -> UNAuthorizationStatus?
    let requestAuthorization: @MainActor () async -> Void
    @AppStorage(NativeChatNotificationPreferences.repliesKey) private var completedReplies: Bool?
    @AppStorage(NativeChatNotificationPreferences.approvalsKey) private var pendingApprovals: Bool?
    @State private var loaded = false
    @State private var status: UNAuthorizationStatus?
    @State private var isRequestingPermission = false
    @State private var permissionRefreshID = 0

    var body: some View {
        Form {
            Section("Notification permission") {
                Text(authorizationSummary).settingsAnchor(.notificationPermission)
                if status == .denied {
                    Text("Manage Fusion notifications in macOS System Settings → Notifications.")
                        .foregroundStyle(.secondary)
                }
            }
            Section("Chat notifications") {
                Toggle("Completed replies", isOn: notificationBinding($completedReplies))
                    .accessibilityIdentifier("settings.notifications.completedReplies")
                    .settingsAnchor(.completedReplies)
                Toggle("Pending approvals", isOn: notificationBinding($pendingApprovals))
                    .accessibilityIdentifier("settings.notifications.pendingApprovals")
                    .settingsAnchor(.pendingApprovals)
                if isAllowed {
                    Text("Fusion notifies you while the app is inactive.")
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(isRequestingPermission || (!isAllowed && status != .notDetermined))
        }
        .formStyle(.grouped)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            permissionRefreshID &+= 1
        }
        .task(id: permissionRefreshID) {
            guard !isRequestingPermission else { return }
            let current = await readStatus()
            guard !Task.isCancelled, !isRequestingPermission else { return }
            status = current
            loaded = true
        }
    }

    private var isAllowed: Bool { status == .authorized || status == .provisional }

    private func notificationBinding(_ choice: Binding<Bool?>) -> Binding<Bool> {
        Binding(get: { isAllowed && (choice.wrappedValue ?? true) }, set: { enabled in
            if isAllowed {
                choice.wrappedValue = enabled
                return
            }
            guard enabled, status == .notDetermined, !isRequestingPermission else { return }
            isRequestingPermission = true
            permissionRefreshID &+= 1
            // The first OS grant applies to both categories. An absent
            // preference should only turn on for the category requested here.
            if completedReplies == nil { completedReplies = false }
            if pendingApprovals == nil { pendingApprovals = false }
            Task {
                await requestAuthorization()
                status = await readStatus()
                loaded = true
                if isAllowed { choice.wrappedValue = true }
                isRequestingPermission = false
            }
        })
    }

    private var authorizationSummary: String {
        guard loaded else { return "Checking permission…" }
        guard let status else { return "Permission status is unavailable." }
        switch status {
        case .authorized, .provisional: return "Allowed"
        case .denied: return "Denied"
        case .notDetermined: return "Permission has not been requested."
        default: return "Permission status is unavailable."
        }
    }
}

private struct SettingsNavigation: View {
#if DEBUG && !FUSION_RELEASE_BUILD
    @Environment(\.measuresSettingsSearchResults) private var measuresSearchResults
#endif
    let selection: NativeSettingsTab
    @Binding var filter: String
    let includeRavenSettings: Bool
    let select: (NativeSettingsTab, NativeSetting?) -> Void
    @Environment(\.fusionReduceMotion) private var reduceMotion
    @State private var hoveredTab: NativeSettingsTab?
    @State private var hoveredSetting: NativeSetting?
    @FocusState private var searchFocused: Bool

    private struct Group {
        let title: String
        let tabs: [NativeSettingsTab]
        var matches: [NativeSettingsSearch.Match] = []
    }

    private static let groups = [
        Group(title: "App preferences", tabs: [.general]),
        Group(title: "Model connections and usage", tabs: [.models, .usage]),
        Group(title: "Workspace and tools", tabs: [.agentAccess, .skills, .extensions, .folderAccess, .terminal, .connectedServers]),
        Group(title: "Account and sync", tabs: [.account]),
        Group(title: "Notifications and diagnostics", tabs: [.notifications, .diagnostics]),
    ]

    private var matchingGroups: [Group] {
        Self.groups.compactMap { group in
            let matches = NativeSettingsSearch.matches(filter,
                tabs: group.tabs.filter(NativeSettingsTab.availableTabs.contains),
                includeRavenSettings: includeRavenSettings, sectionWords: \.searchTerms)
            return matches.isEmpty ? nil : Group(title: group.title, tabs: group.tabs, matches: matches)
        }
    }

    var body: some View {
        let groups = matchingGroups
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Spectrum.Space.sm) {
                TextField("Search settings", text: $filter)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .defaultFocus($searchFocused, false)
                    .focusEffectDisabled()
                    .accessibilityLabel("Search settings")
                    .accessibilityIdentifier("settings.navigation.filter")
                    .onSubmit {
                        if let best = NativeSettingsSearch.best(filter, in: groups.flatMap(\.matches)) {
                            select(best.tab, best.setting)
                        }
                    }
                if !filter.isEmpty {
                    Button("Clear settings filter", systemImage: "xmark.circle.fill") { filter = "" }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.plain)
                        .foregroundStyle(Spectrum.secondary)
                        .accessibilityLabel("Clear settings filter")
                        .accessibilityIdentifier("settings.navigation.clearFilter")
                }
            }
            .padding(.horizontal, Spectrum.Space.md)
            .frame(minHeight: 32)
            .background(Spectrum.raised, in: RoundedRectangle(cornerRadius: Spectrum.Radius.md, style: .continuous))
            .overlay {
                // The system field draws its ring in the macOS accent, not Fusion's.
                RoundedRectangle(cornerRadius: Spectrum.Radius.md, style: .continuous)
                    .strokeBorder(searchFocused ? Spectrum.accent : Spectrum.subtleSeparator,
                                  lineWidth: searchFocused ? 2 : 1)
                    .allowsHitTesting(false)
            }
            .padding(.horizontal, Spectrum.Space.lg)
            .padding(.top, Spectrum.Space.md)
            .padding(.bottom, Spectrum.Space.sm)

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: Spectrum.Space.md) {
                    if groups.isEmpty {
                        Text("No matching settings")
                            .font(.callout)
                            .foregroundStyle(Spectrum.secondary)
                            .padding(Spectrum.Space.sm)
                    }
                    ForEach(groups, id: \.title) { group in
                        VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
                            Text(group.title)
                                .font(.system(size: Spectrum.TypeSize.caption, weight: .semibold))
                                .foregroundStyle(Spectrum.secondary)
                                .padding(.leading, Spectrum.Space.sm)
                                .accessibilityAddTraits(.isHeader)
                            VStack(spacing: 0) {
                                ForEach(group.matches, id: \.tab) { match in
                                    categoryRow(match.tab)
                                    ForEach(match.settings) { settingRow($0) }
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Spectrum.Space.sm)
                .padding(.vertical, Spectrum.Space.xs)
            }
        }
        .frame(width: 208)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(Spectrum.sidebar)
    }

    private func categoryRow(_ tab: NativeSettingsTab) -> some View {
        let isSelected = tab == selection
        let isHovered = hoveredTab == tab
        return Button { select(tab, nil) } label: {
            HStack(spacing: Spectrum.Space.sm) {
                Image(systemName: tab.symbol)
                    .frame(width: Spectrum.Metric.actionIcon)
                    .accessibilityHidden(true)
                Text(tab.title)
            }
            .font(.system(size: Spectrum.TypeSize.control, weight: isSelected ? .semibold : .regular))
            .foregroundStyle(Spectrum.text)
            .padding(.horizontal, Spectrum.Space.sm)
            .frame(maxWidth: .infinity, minHeight: Spectrum.Metric.control, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: Spectrum.Radius.md, style: .continuous)
                    .fill(isSelected ? Spectrum.selection : (isHovered ? Spectrum.interactive : Color.clear))
                    .animation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion), value: isSelected)
                    .animation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion), value: isHovered)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .onHover { hovering in
            if hovering { hoveredTab = tab }
            else if hoveredTab == tab { hoveredTab = nil }
        }
        .accessibilityLabel(tab.title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("settings.navigation.\(tab.rawValue)")
    }

    private func settingRow(_ setting: NativeSetting) -> some View {
        Button { select(setting.tab, setting) } label: {
            Text(setting.title)
                .font(.system(size: Spectrum.TypeSize.small))
                .foregroundStyle(Spectrum.text)
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.leading)
                .padding(.leading, Spectrum.Space.sm + Spectrum.Metric.actionIcon + Spectrum.Space.sm)
                .padding(.trailing, Spectrum.Space.sm)
                .padding(.vertical, Spectrum.Space.xs)
                .frame(maxWidth: .infinity, minHeight: Spectrum.Metric.control, alignment: .leading)
                .background {
                    RoundedRectangle(cornerRadius: Spectrum.Radius.md, style: .continuous)
                        .fill(hoveredSetting == setting ? Spectrum.interactive : Color.clear)
                        .animation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion), value: hoveredSetting)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .onHover { hovering in
            if hovering { hoveredSetting = setting }
            else if hoveredSetting == setting { hoveredSetting = nil }
        }
        .accessibilityLabel("\(setting.title), \(setting.tab.title)")
        .accessibilityIdentifier("settings.navigation.setting.\(setting.rawValue)")
#if DEBUG && !FUSION_RELEASE_BUILD
        .background {
            if measuresSearchResults { SettingsSearchResultProbe(setting: setting).accessibilityHidden(true) }
        }
#endif

    }
}

#if DEBUG && !FUSION_RELEASE_BUILD
extension EnvironmentValues {
    @Entry var measuresSettingsSearchResults = false
}

final class SettingsSearchResultMarker: NSView {
    var setting: NativeSetting?
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct SettingsSearchResultProbe: NSViewRepresentable {
    let setting: NativeSetting
    func makeNSView(context: Context) -> SettingsSearchResultMarker { SettingsSearchResultMarker() }
    func updateNSView(_ view: SettingsSearchResultMarker, context: Context) { view.setting = setting }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: SettingsSearchResultMarker, context: Context) -> CGSize? {
        guard let width = proposal.width, let height = proposal.height else { return nil }
        return CGSize(width: width, height: height)
    }
}
#endif

private extension NativeSettingsTab {
    var searchTerms: String {
        switch self {
        case .models: "model connections local API provider endpoint ChatGPT Claude Codex Ollama"
        case .usage: "limits requests tokens credits"
        case .account: "sync sign in server sharing hosted citations"
        case .agentAccess: "approval permissions"
        case .skills: "instructions prompts guidance slash command"
        case .extensions: "MCP tools workflows runbooks"
        case .folderAccess: "folders directory project permissions"
        case .terminal: "shell command setup"
        case .connectedServers: "server remote SSH hosts"
        case .notifications: "permissions alerts approvals replies"
        case .diagnostics: "CLI compatibility workspace rejections"
        case .general: "app preferences appearance theme icon chat keyboard shortcuts browser updates version"
        }
    }

    var symbol: String {
        switch self {
        case .models: "cpu"
        case .usage: "chart.bar"
        case .account: "person.crop.circle"
        case .agentAccess: "hand.raised"
        case .skills: "text.book.closed"
        case .extensions: "puzzlepiece.extension"
        case .folderAccess: "folder"
        case .terminal: "terminal"
        case .connectedServers: "server.rack"
        case .notifications: "bell"
        case .diagnostics: "stethoscope"
        case .general: "gearshape"
        }
    }
}

private struct SettingsWindowBackground: NSViewRepresentable {
    @Binding var filter: String

    func makeNSView(context: Context) -> BackgroundView { BackgroundView() }
    func updateNSView(_ view: BackgroundView, context: Context) {
        view.filter = $filter
        view.configure()
    }

    final class BackgroundView: NSView {
        var filter: Binding<String>?
        private var keyMonitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor); self.keyMonitor = nil }
            guard window != nil else { return }
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window, event.window === window,
                      window.isKeyWindow, window.attachedSheet == nil else { return event }
                let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
                let commandW = modifiers == .command && event.charactersIgnoringModifiers?.lowercased() == "w"
                let escape = modifiers.isEmpty && event.keyCode == 53
                guard commandW || escape else { return event }
                if escape {
                    if let filter = self.filter, !filter.wrappedValue.isEmpty {
                        filter.wrappedValue = ""
                        return nil
                    }
                    if let editor = window.firstResponder as? NSTextView, editor.isEditable {
                        _ = window.makeFirstResponder(nil)
                        return nil
                    }
                }
                window.performClose(nil)
                return nil
            }
            configure()
        }

        deinit { if let keyMonitor { NSEvent.removeMonitor(keyMonitor) } }
        override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); configure() }

        func configure() {
            guard let window else { return }
            if !window.styleMask.contains([.closable, .resizable]) {
                window.styleMask.formUnion([.closable, .resizable])
            }
            window.titlebarAppearsTransparent = true
            effectiveAppearance.performAsCurrentDrawingAppearance {
                window.backgroundColor = Spectrum.nativeRail
            }
        }
    }
}
