import AppKit
import FusionCore
import SwiftUI

enum WorkspacePaneCommand: String {
    case moveLeft = "Move Pane Left"
    case moveRight = "Move Pane Right"
    case grow = "Grow Pane"
    case shrink = "Shrink Pane"

    var shortcut: KeyboardShortcut {
        let key: KeyEquivalent = switch self {
        case .moveLeft: "["
        case .moveRight: "]"
        case .grow: "="
        case .shrink: "-"
        }
        // Command–Option–equals/minus are macOS Accessibility Zoom shortcuts.
        return KeyboardShortcut(key, modifiers: [.command, .control])
    }

    @MainActor func isEnabled(in workspace: WorkspaceStore) -> Bool {
        switch self {
        case .moveLeft: workspace.canMovePane(workspace.layout.focusedPaneID, by: -1)
        case .moveRight: workspace.canMovePane(workspace.layout.focusedPaneID, by: 1)
        case .grow, .shrink: workspace.canResizeWorkbenchPane
        }
    }

    @MainActor func perform(in workspace: WorkspaceStore) {
        switch self {
        case .moveLeft: workspace.move(workspace.layout.focusedPaneID, by: -1)
        case .moveRight: workspace.move(workspace.layout.focusedPaneID, by: 1)
        case .grow: workspace.resizeWorkbenchPane(by: 1)
        case .shrink: workspace.resizeWorkbenchPane(by: -1)
        }
    }
}

struct WorkspaceCommands: Commands {
    let projectServices: NativeProjectServices?
    var settingsRouter: NativeSettingsWorkspaceRouter? = nil
    var agentRunStop: NativeAgentRunStopCoordinator? = nil
    var quitCoordinator: NativeQuitCoordinator? = nil
    @Environment(\.openWindow) private var openWindow
    @FocusedValue(\.workspaceStore) private var workspace

    private func paneButton(_ command: WorkspacePaneCommand) -> some View {
        Button(command.rawValue) {
            if let workspace { command.perform(in: workspace) }
        }
        .keyboardShortcut(command.shortcut)
        .disabled(workspace.map { command.isEnabled(in: $0) } != true)
    }

    private func showCommandDeck() {
        guard let workspace else { return }
        let actions = Self.commandDeckActions(for: workspace, openSettings: { tab in
            if let tab { settingsRouter?.requestSettingsTab(tab) }
            openWindow(id: FusionSettingsView.windowID)
        }, openNewWindow: {
            openWindow(id: "workspace", value: UUID())
        })
        workspace.presentCommandDeck(actions: actions)
    }

    @MainActor static func commandDeckActions(
        for workspace: WorkspaceStore,
        openSettings: @escaping @MainActor (NativeSettingsTab?) -> Void,
        openNewWindow: @escaping @MainActor () -> Void
    ) -> [WorkspaceDeckAction] {
        var actions: [WorkspaceDeckAction] = [
            .init(title: "New Chat", shortcut: "⌘N", isEnabled: workspace.canCreateChat) { [weak workspace] in workspace?.createChat() },
            .init(title: "New Window", shortcut: "⇧⌘N", run: openNewWindow),
            .init(title: "New File", shortcut: "⌥⌘N", isEnabled: workspace.canCreateNewFile) { [weak workspace] in workspace?.createNewFile() },
            .init(title: "New Folder…", isEnabled: workspace.canUseDeckProjectActions) { [weak workspace] in
                workspace?.requestDeckProjectAction(.newFolder)
            },
            .init(title: "Open Project", shortcut: "⌘O", isEnabled: workspace.projects?.canChooseFolder == true) { [weak workspace] in workspace?.openProject() },
            .init(title: "Quick Open File", shortcut: "⌘P",
                  isEnabled: workspace.isNewTabPagePresented ? workspace.canOpenFilesFromNewTab : workspace.canPresentQuickOpen) { [weak workspace] in
                if workspace?.isNewTabPagePresented == true { workspace?.openFilesFromNewTab() }
                else { workspace?.presentQuickOpen() }
            },
            .init(title: workspace.focusedDocumentSaveTitle, shortcut: "⌘S", isEnabled: workspace.canSaveFocusedDocument) { [weak workspace] in workspace?.saveFocusedDocument() },
            .init(title: "Find in Document", shortcut: "⌘F", isEnabled: workspace.canFindFocusedDocument) { [weak workspace] in workspace?.findFocusedDocument() },
            .init(title: "Search Workspace Contents", isEnabled: workspace.canUseDeckProjectActions) { [weak workspace] in
                workspace?.requestDeckProjectAction(.searchContents)
            },
            .init(title: "Search Workspace Symbols", isEnabled: workspace.canUseDeckProjectActions) { [weak workspace] in
                workspace?.requestDeckProjectAction(.searchSymbols)
            },
            .init(title: "Show Problems", shortcut: "⇧⌘M", isEnabled: workspace.canShowFocusedProblems) { [weak workspace] in
                workspace?.showFocusedProblems()
            },
            .init(title: "Open Browser Preview", isEnabled: workspace.canInteractWithWorkPanel &&
                  (workspace.layout.panes.contains { $0.kind == .browser } || workspace.canAddPane)) { [weak workspace] in
                workspace?.select(.browser)
            },
            .init(title: "Show Git Changes", isEnabled: workspace.canOpenGitChangesFromNewTab) { [weak workspace] in
                workspace?.openGitChangesFromNewTab()
            },
            .init(title: "Export Current Chat…", isEnabled: workspace.canExportFocusedChat) { [weak workspace] in
                workspace?.exportFocusedChat()
            },
            .init(title: workspace.focusFieldActionTitle, shortcut: "⇧⌘F", isEnabled: workspace.canInteractWithWorkPanel) { [weak workspace] in
                workspace?.toggleFocusField()
            },
            .init(title: "Go to Line", shortcut: "⌃G", isEnabled: workspace.canGoToLineInFocusedDocument) { [weak workspace] in workspace?.goToLineInFocusedDocument() },
            .init(title: "Format Active Document", shortcut: "⇧⌥F", isEnabled: workspace.canFormatFocusedDocument) { [weak workspace] in
                workspace?.formatFocusedDocument()
            },
            .init(title: "Focus Next Pane", shortcut: "⌥⌘]") { [weak workspace] in workspace?.focusNextPane() },
            .init(title: "Focus Previous Pane", shortcut: "⌥⌘[") { [weak workspace] in workspace?.focusPreviousPane() },
            .init(title: "Settings", shortcut: "⌘,") { openSettings(nil) },
        ]
        actions += NativeSettingsTab.availableTabs.map { tab in
            .init(title: tab == .account ? "Profile and Account Settings" : "\(tab.title) Settings") { openSettings(tab) }
        }
        actions += NavigationDestination.allCases.map { destination in
            .init(title: "Show \(destination.title)", shortcut: destination == .memory ? "⌥⌘G" : nil) { [weak workspace] in
                workspace?.select(destination)
            }
        }
        actions.append(runLedgerDeckAction(for: workspace))
        actions += LayoutPreset.allCases.map { preset in
            .init(title: "Layout · \(preset.title)", isEnabled: workspace.canRequestLayoutPreset) { [weak workspace] in
                workspace?.requestPreset(preset)
            }
        }
        return actions
    }

    @MainActor static func runLedgerDeckAction(for workspace: WorkspaceStore) -> WorkspaceDeckAction {
        .init(title: "Open Run Ledger", isEnabled: workspace.canShowRunLedger) { [weak workspace] in
            workspace?.requestRunLedger()
        }
    }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Chat") { workspace?.createChat() }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(workspace?.canCreateChat != true)
            Button("New Work Tab") { workspace?.requestNewWorkTab() }
                .keyboardShortcut("t", modifiers: .command)
                .disabled(workspace?.destination.paneKind == nil || workspace?.maximizedPaneID != nil
                    || workspace?.canInteractWithWorkPanel != true)
            Button("New Window") { openWindow(id: "workspace", value: UUID()) }
                .keyboardShortcut("n", modifiers: [.command, .shift])
            Button("New File") { workspace?.createNewFile() }
                .keyboardShortcut("n", modifiers: [.command, .option])
                .disabled(workspace?.canCreateNewFile != true)
            Button("Open Project…") { workspace?.openProject() }
                .keyboardShortcut("o", modifiers: .command)
                .disabled(workspace?.projects?.canChooseFolder != true || workspace?.hasPendingConfirmation == true)
            Button("Quick Open…") {
                if workspace?.isNewTabPagePresented == true { workspace?.openFilesFromNewTab() }
                else { workspace?.presentQuickOpen() }
            }
            .keyboardShortcut("p", modifiers: .command)
            .disabled(workspace.map { $0.isNewTabPagePresented ? $0.canOpenFilesFromNewTab : $0.canPresentQuickOpen } != true)
        }
        CommandGroup(replacing: .saveItem) {
            Button(workspace?.focusedDocumentSaveTitle ?? "Save") { workspace?.saveFocusedDocument() }
                .keyboardShortcut("s", modifiers: .command)
                .disabled(workspace?.canSaveFocusedDocument != true)
        }
        CommandGroup(after: .textEditing) {
            Button("Find…") { workspace?.findFocusedDocument() }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(workspace?.canFindFocusedDocument != true)
            Button("Go to Line…") { workspace?.goToLineInFocusedDocument() }
                .keyboardShortcut("g", modifiers: .control)
                .disabled(workspace?.canGoToLineInFocusedDocument != true)
            Button("Complete Code") { workspace?.completeFocusedDocument() }
                .keyboardShortcut(.space, modifiers: .control)
                .disabled(workspace?.canCompleteFocusedDocument != true)
            Button("Format Document") { workspace?.formatFocusedDocument() }
                .keyboardShortcut("f", modifiers: [.shift, .option])
                .disabled(workspace?.canFormatFocusedDocument != true)
                .help(workspace?.focusedDocumentFormatUnavailableReason ?? "Format the active document without AI")
        }
        CommandMenu("Workspace") {
            Button("Command Deck…") { showCommandDeck() }
                .keyboardShortcut("k", modifiers: [.command, .shift])
                .disabled(workspace?.canPresentCommandDeck != true)
            Button(workspace?.focusFieldActionTitle ?? "Enter Focus Field") { workspace?.toggleFocusField() }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .disabled(workspace?.canInteractWithWorkPanel != true)
            NativeAgentRunStopMenuItem(coordinator: agentRunStop,
                quitCoordinator: quitCoordinator)
            Divider()
            ForEach(NavigationDestination.allCases) { destination in
                if destination == .memory {
                    Button(destination.title) { workspace?.select(destination) }
                        .keyboardShortcut("g", modifiers: [.command, .option])
                        .disabled(workspace == nil)
                } else {
                    Button(destination.title) { workspace?.select(destination) }
                        .disabled(workspace == nil)
                }
            }
            Divider()
            Menu("Layout") {
                ForEach(LayoutPreset.allCases, id: \.self) { preset in
                    Button(preset.title) { workspace?.requestPreset(preset) }
                }
            }
            .disabled(workspace?.canRequestLayoutPreset != true)
            Divider()
            Menu("Swift Language Services") {
                let action = workspace?.languageServiceAction()
                Button(action?.owner.phase == .unavailable ? "Retry Swift Language Services" : "Enable Swift Language Services") {
                    workspace?.enableLanguageService(action)
                }
                .disabled(workspace?.canEnableLanguageService(action) != true)
                Button("Turn Off Swift Language Services") { workspace?.stopLanguageService(action) }
                    .disabled(workspace?.canStopLanguageService(action) != true)
            }
            Divider()
            Button(ProjectProfileRecoveryPresentation.actionTitle) {
                if let projectServices { workspace?.requestProfileRecovery(using: projectServices) }
            }
            .disabled(!ProjectProfileRecoveryPresentation.canRequest(
                state: projectServices?.recoveryState ?? .idle, windowPhase: workspace?.projects?.phase,
                hasPendingDialog: workspace?.hasPendingConfirmation == true))
        }
        CommandMenu("Chat") {
            Button("Choose Model…") { workspace?.requestFocusedChatModelChooser() }
                .keyboardShortcut("m", modifiers: [.command, .shift])
                .disabled(workspace?.canChooseFocusedChatModel != true)
            Button("Project Tools…") { workspace?.requestFocusedProjectTools() }
                .keyboardShortcut("p", modifiers: [.command, .shift])
                .disabled(workspace?.canOpenFocusedProjectTools != true)
            Divider()
            Button("Send Message") { workspace?.sendFocusedChat() }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(workspace?.canSendFocusedChat != true)
            Button("Stop Response") { workspace?.stopFocusedChat() }
                .disabled(workspace?.canStopFocusedChat != true)
            Button("Retry Last Response") { workspace?.retryFocusedChat() }
                .disabled(workspace?.canRetryFocusedChat != true)
            Divider()
            Button(workspace?.focusedChatIsPinned == true ? "Unpin Chat" : "Pin Chat") {
                workspace?.toggleFocusedChatListFlag(.pinned)
            }
            .disabled(workspace?.canChangeFocusedChatListFlags != true || workspace?.focusedChatIsArchived == true)
            Button(workspace?.focusedChatIsArchived == true ? "Restore Chat" : "Archive Chat") {
                workspace?.toggleFocusedChatListFlag(.archived)
            }
            .disabled(workspace?.canChangeFocusedChatListFlags != true)
            Button(workspace?.showsArchivedChats == true ? "Show Active Chats" : "Show Archived Chats") {
                workspace?.toggleArchivedChats()
            }
            .disabled(workspace?.canShowArchivedChats != true)
            Divider()
            Button("Rename Selected Chat…") { workspace?.requestFocusedChatRename() }
                .disabled(workspace?.canManageFocusedChat != true)
            Button("Delete Selected Chat…") { workspace?.requestFocusedChatDelete() }
                .disabled(workspace?.canManageFocusedChat != true)
            Divider()
            Button(workspace?.isSelectingChats == true ? "Finish Selecting Chats" : "Select Chats…") {
                if workspace?.isSelectingChats == true {
                    workspace?.endChatSelection()
                } else {
                    workspace?.beginChatSelection()
                }
            }
            .disabled(workspace?.canSelectChats != true)
            Button("Delete Selected Chats…", role: .destructive) { workspace?.requestBulkChatDelete() }
                .disabled(workspace?.canRequestBulkChatDelete != true)
        }

        CommandMenu("Browser") {
            Button("Open Location…") { workspace?.focusActiveBrowserAddress() }
                .keyboardShortcut("l", modifiers: .command)
                .disabled(workspace?.canFocusActiveBrowserAddress != true)
            Divider()
            Button("Back") { workspace?.activeBrowserGoBack() }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(workspace?.canActiveBrowserGoBack != true)
            Button("Forward") { workspace?.activeBrowserGoForward() }
                .keyboardShortcut("]", modifiers: .command)
                .disabled(workspace?.canActiveBrowserGoForward != true)
        }
        CommandMenu("Pane") {
            Button(workspace?.layout.isWorkPanelVisible == true ? "Hide Work Panel" : "Show Work Panel") {
                workspace?.setPanelCollapsed(workspace?.layout.isWorkPanelVisible == true)
            }
            .disabled(workspace?.layout.workTabs.isEmpty != false || workspace?.canInteractWithWorkPanel != true)
            Divider()
            Button("Close File Tab") {
                workspace?.requestFocusedTabClose()
            }
            .keyboardShortcut("w", modifiers: [.command, .option])
            .disabled(workspace?.canCloseFocusedTab != true)
            Divider()
            Button("Add Chat Pane") { workspace?.add(.chat) }
                .disabled(workspace?.canAddPane != true)
            Button("Add Code Workspace") { workspace?.add(.code) }
                .disabled(workspace?.canAddPane != true)
            Button("Add Terminal") { workspace?.add(.terminal) }
                .disabled(workspace?.canAddPane != true)
            Button("Add Browser") { workspace?.add(.browser) }
                .disabled(workspace?.canAddPane != true)
            Divider()
            Button("Focus Next Pane") { workspace?.focusNextPane() }
                .keyboardShortcut("]", modifiers: [.command, .option])
                .disabled(workspace == nil)
            Button("Focus Previous Pane") { workspace?.focusPreviousPane() }
                .keyboardShortcut("[", modifiers: [.command, .option])
                .disabled(workspace?.canChangeWorkPanelPresentation != true)
            Button("Next Work Tab") { workspace?.selectNextWorkTab() }
                .keyboardShortcut("]", modifiers: [.command, .option, .shift])
                .disabled(workspace?.canChangeWorkPanelPresentation != true || workspace?.layout.workTabs.isEmpty != false)
            Button("Previous Work Tab") { workspace?.selectPreviousWorkTab() }
                .keyboardShortcut("[", modifiers: [.command, .option, .shift])
                .disabled(workspace?.canChangeWorkPanelPresentation != true || workspace?.layout.workTabs.isEmpty != false)
            paneButton(.moveLeft)
            paneButton(.moveRight)
            Divider()
            Button("Snap Pane Left") {
                if let workspace { workspace.usePaneAsPrimary(workspace.layout.focusedPaneID) }
            }
            .keyboardShortcut(.leftArrow, modifiers: [.command, .option, .shift])
            .disabled(workspace?.layout.workTabs.isEmpty != false || workspace?.canInteractWithWorkPanel != true)
            Button("Snap Pane Right") {
                if let workspace { workspace.snapPaneRight(workspace.layout.focusedPaneID) }
            }
            .keyboardShortcut(.rightArrow, modifiers: [.command, .option, .shift])
            .disabled(workspace?.layout.workTabs.isEmpty != false || workspace?.canInteractWithWorkPanel != true)
            Button(workspace?.layout.splitPaneID != nil && workspace?.layout.splitPaneID == workspace?.layout.focusedPaneID
                   ? "Dock as Tab" : "Split Pane Below") {
                if let workspace { workspace.toggleWorkbenchSplit(workspace.layout.focusedPaneID) }
            }
            .keyboardShortcut(.downArrow, modifiers: [.command, .option, .shift])
            .disabled((workspace?.layout.workTabs.count ?? 0) < 2 ||
                workspace?.layout.workPanel.primaryPaneID == workspace?.layout.focusedPaneID ||
                workspace?.canInteractWithWorkPanel != true)
            Button(workspace?.maximizedPaneID == nil ? "Maximize Pane" : "Restore Pane") {
                if let workspace { workspace.togglePaneMaximized(workspace.layout.focusedPaneID) }
            }
            .keyboardShortcut(.upArrow, modifiers: [.command, .option, .shift])
            .disabled(workspace?.canInteractWithWorkPanel != true)
            Button(workspace.flatMap { $0.layout.poppedPanes[$0.layout.focusedPaneID] } == nil ? "Pop Out Pane" : "Redock Pane") {
                if let workspace { workspace.togglePanePopOut(workspace.layout.focusedPaneID) }
            }
            .keyboardShortcut("u", modifiers: [.command, .option])
            .disabled(workspace?.canInteractWithWorkPanel != true)
            paneButton(.grow)
            paneButton(.shrink)
            Divider()
            Button("Close Pane") {
                if let workspace { workspace.requestClose(workspace.layout.focusedPaneID) }
            }
            .keyboardShortcut("w", modifiers: [.command, .shift])
            .disabled((workspace?.layout.panes.count ?? 0) < 2)
        }
    }
}

/// Shared by the production Workspace menu and its hosted accessibility check.
/// Stop state remains owned by the app coordinator, including across windows.
struct NativeAgentRunStopMenuItem: View {
    let coordinator: NativeAgentRunStopCoordinator?
    var isQuitting = false
    var quitCoordinator: NativeQuitCoordinator? = nil
    private var currentlyQuitting: Bool { quitCoordinator?.isQuitting ?? isQuitting }

    var body: some View {
        Button("Stop All Agent Runs") {
            // Read the retained owner at invocation too: menu tracking may have
            // begun before Quit fenced admission in another window.
            _ = coordinator?.stopFromCommand(isQuitting: currentlyQuitting) { message in
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "Some agent runs could not be stopped"
                alert.informativeText = message
                alert.addButton(withTitle: "OK")
                if let parent = NativeApplicationDelegate.quitReviewParent(
                    for: NSApp.keyWindow, mainWindow: NSApp.mainWindow), parent.attachedSheet == nil {
                    alert.beginSheetModal(for: parent)
                } else {
                    alert.runModal()
                }
            }
        }
        .disabled(coordinator?.canStopAll(isQuitting: currentlyQuitting) != true)
        .accessibilityIdentifier("workspace.stopAllAgentRuns")
    }
}
