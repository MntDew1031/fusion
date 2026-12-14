import AppKit
import SwiftUI
import UserNotifications

enum NativeSettingsTab: String, CaseIterable {
    static let storageKey = "fusion.native.settingsTab"
    case models, usage, account, agentAccess, extensions, folderAccess, terminal, connectedServers, notifications, diagnostics, general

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
    @AppStorage(ChatThinkingView.defaultExpansionKey) private var expandsChatReasoning = false
    @AppStorage(NativeAppearance.storageKey) private var appearance = NativeAppearance.system
    @AppStorage(NativeAppIcon.storageKey) private var appIcon = NativeAppIcon.galaxy
    @AppStorage(NativeSettingsTab.storageKey) private var selectedTab = NativeSettingsTab.models
    @State private var approvalSettings = NativeAgentApprovalSettings.shared
    @State private var showingKeyboardShortcuts = false
    @State private var titlebarInset: CGFloat = 0
    @Environment(NativeSettingsWorkspaceRouter.self) private var workspaceRouter: NativeSettingsWorkspaceRouter?
    @Environment(NativeUpdateController.self) private var updates: NativeUpdateController?

    var body: some View {
        settingsContent.background { SettingsWindowBackground().frame(width: 0, height: 0) }
    }

    private var settingsContent: some View {
        VStack(spacing: 0) {
            SettingsTabBar(selection: $selectedTab)
                .padding(.horizontal, Spectrum.Space.lg)
                .frame(height: Spectrum.Metric.header)
            selectedContent
                .contentMargins(.horizontal, Spectrum.Space.xl, for: .scrollContent)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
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
                selectedTab = tab
            }
        }
        .onChange(of: appIcon) { _, _ in NativeAppIcon.applyCurrent() }
        .onChange(of: appearance) { _, _ in NativeAppIcon.applyCurrent() }
    }

    @ViewBuilder private var selectedContent: some View {
        switch selectedTab {
        case .models:
#if FUSION_CUSTOM_CATALOG_QA_PROFILE
            ModelsSettingsView(showsSubscriptionAccounts: false)
#else
            ModelsSettingsView()
#if !FUSION_QA_PROFILE
                .task { await NativeVendorProgramSettings.shared.prepareOnce() }
#endif
#endif
#if FUSION_CUSTOM_CATALOG_QA_PROFILE
        case .usage, .account, .agentAccess, .extensions, .folderAccess, .terminal, .connectedServers, .notifications, .diagnostics:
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
                } footer: { Text("Default for new chats.") }
            }
            .formStyle(.grouped)
        case .extensions:
            NativeExtensionsSettingsView(store: extensions, project: workspaceRouter?.extensionProject)
        case .folderAccess:
            Form {
                Section("Folder access") {
                    Button("Manage folder access…") { workspaceRouter?.requestFolderAccess() }
                        .disabled(workspaceRouter?.canManageFolderAccess != true)
                        .accessibilityLabel("Manage folder access")
                        .help("Review or forget saved folder permissions in the active workspace window")
                    if workspaceRouter?.canManageFolderAccess != true {
                        Text("Open a workspace window to review saved folder permissions.")
                            .foregroundStyle(.secondary)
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
                    Toggle("Use monospaced composer text", isOn: $monospacedComposer)
                }
                Section("Chat") {
                    Toggle("Expand reasoning by default", isOn: $expandsChatReasoning)
                }
                Section("Keyboard shortcuts") {
                    Button(showingKeyboardShortcuts ? "Hide keyboard shortcuts" : "Show keyboard shortcuts") {
                        showingKeyboardShortcuts.toggle()
                    }
                    .accessibilityIdentifier("settings.general.keyboardShortcuts.toggle")
                    if showingKeyboardShortcuts {
                        Text("Shortcuts act on the focused chat or workspace. Unavailable actions stay disabled.")
                            .foregroundStyle(.secondary)
                        shortcutGuideRow("Send message", keys: "Return in composer · ⌘Return in focused chat",
                                         id: "send")
                        shortcutGuideRow("New line", keys: "⇧Return in composer", id: "newline")
                        shortcutGuideRow("Command Deck", keys: "⇧⌘K", id: "commandDeck")
                        shortcutGuideRow("Save current file", keys: "⌘S", id: "save")
                        shortcutGuideRow("New chat", keys: "⌘N", id: "newChat")
                        shortcutGuideRow("Open project", keys: "⌘O", id: "openProject")
                        shortcutGuideRow("Quick Open", keys: "⌘P", id: "quickOpen")
                        shortcutGuideRow("Find in document", keys: "⌘F", id: "find")
                        shortcutGuideRow("Go to line", keys: "⌃G", id: "goToLine")
                        shortcutGuideRow("Focus next pane", keys: "⌥⌘]", id: "nextPane")
                        shortcutGuideRow("Focus previous pane", keys: "⌥⌘[", id: "previousPane")
                    }
                }
                Section("App icon") {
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

private struct NativeUpdatesSettingsSection: View {
    @Bindable var updates: NativeUpdateController
    @State private var showingNotes = false

    var body: some View {
        Section("Updates") {
            Text("Installed: Fusion \(updates.installedVersion)")
            Text("Last checked: \(updates.lastCheck?.formatted(date: .abbreviated, time: .shortened) ?? "Never")")
                .foregroundStyle(.secondary)
            Toggle("Check for updates automatically", isOn: $updates.checksAutomatically)
            HStack {
                Button("Check now") { Task { await updates.checkNow() } }
                    .disabled(updates.isChecking || updates.isRestartPending)
                if updates.readyPresentation != nil {
                    Button("Update") { updates.restartToUpdate() }
                        .buttonStyle(.borderedProminent)
                        .tint(Spectrum.wordmarkAccent)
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
            if let status = updates.status { Text(status).foregroundStyle(.secondary) }
            if let problem = updates.updateProblem { NativeUpdateProblemLabel(problem: problem) }
            if let available = updates.availablePresentation {
                Text(available.title)
                    .accessibilityIdentifier("fusion.update.settings.available")
                if !available.notes.isEmpty {
                    Text(verbatim: available.notes)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("fusion.update.settings.notes")
                }
            }
            if let version = updates.readyVersion {
                Text("Update available: Fusion \(version)")
                    .accessibilityIdentifier("fusion.update.settings.ready")
                Button("Release notes") { showingNotes = true }
            }
        }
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
}

private struct NativeNotificationsSettingsView: View {
    let readStatus: @MainActor () async -> UNAuthorizationStatus?
    let requestAuthorization: @MainActor () async -> Void
    @AppStorage(NativeChatNotificationPreferences.repliesKey) private var completedReplies = true
    @AppStorage(NativeChatNotificationPreferences.approvalsKey) private var pendingApprovals = true
    @State private var loaded = false
    @State private var status: UNAuthorizationStatus?

    var body: some View {
        Form {
            Section("Notification permission") {
                Text(authorizationSummary)
                if status == .notDetermined {
                    Button("Allow Notifications") {
                        Task {
                            await requestAuthorization()
                            status = await readStatus()
                        }
                    }
                    .accessibilityIdentifier("settings.notifications.allow")
                } else if status == .denied {
                    Text("Manage Fusion notifications in macOS System Settings → Notifications.")
                        .foregroundStyle(.secondary)
                }
            }
            Section("Chat notifications") {
                Toggle("Completed replies", isOn: $completedReplies)
                    .accessibilityIdentifier("settings.notifications.completedReplies")
                Toggle("Pending approvals", isOn: $pendingApprovals)
                    .accessibilityIdentifier("settings.notifications.pendingApprovals")
                Text("Fusion notifies you while the app is inactive.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task { status = await readStatus(); loaded = true }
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

private struct SettingsTabBar: NSViewRepresentable {
    @Binding var selection: NativeSettingsTab

    func makeCoordinator() -> Coordinator { Coordinator(selection: $selection) }

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl(labels: NativeSettingsTab.availableTabs.map(\.title),
            trackingMode: .selectOne, target: context.coordinator, action: #selector(Coordinator.selectTab(_:)))
        control.segmentDistribution = .fill
        control.selectedSegmentBezelColor = NSColor(Spectrum.accent)
        control.setAccessibilityLabel("Settings section")
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.selection = $selection
        let index = NativeSettingsTab.availableTabs.firstIndex(of: selection) ?? -1
        if control.selectedSegment != index { control.selectedSegment = index }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSSegmentedControl, context: Context) -> CGSize? {
        var size = nsView.intrinsicContentSize
        if let width = proposal.width, width.isFinite { size.width = width }
        return size
    }

    @MainActor final class Coordinator: NSObject {
        var selection: Binding<NativeSettingsTab>

        init(selection: Binding<NativeSettingsTab>) { self.selection = selection }

        @objc func selectTab(_ control: NSSegmentedControl) {
            let tabs = NativeSettingsTab.availableTabs
            guard tabs.indices.contains(control.selectedSegment) else { return }
            selection.wrappedValue = tabs[control.selectedSegment]
        }
    }
}

private struct SettingsWindowBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> BackgroundView { BackgroundView() }
    func updateNSView(_ view: BackgroundView, context: Context) { view.configure() }

    final class BackgroundView: NSView {
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); configure() }
        override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); configure() }

        func configure() {
            guard let window else { return }
            if !window.styleMask.contains(.resizable) {
                window.styleMask.insert(.resizable)
            }
            window.titlebarAppearsTransparent = true
            effectiveAppearance.performAsCurrentDrawingAppearance {
                window.backgroundColor = Spectrum.nativeRail
            }
        }
    }
}
