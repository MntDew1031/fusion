import AppKit
import FusionCore
import SwiftUI

/// Bindings shared by menus, the Command Deck and the Settings shortcut guide.
enum WorkspaceShortcut: CaseIterable {
    enum Scope: Hashable { case workspace, galaxy, composer }

    case newChat, newWorkTab, newWindow, newFile, openProject
    case quickOpen, save, find, goToLine, completeCode
    case format
    case commandDeck, focusField, memory, chooseModel, projectTools, sideChat
    case send, browserLocation, browserBack, browserForward
    case closeFile, nextPane, previousPane, nextWorkTab, previousWorkTab
    case snapLeft, snapRight, splitBelow, toggleMaximize, popOut
    case closePane
    case movePaneLeft, movePaneRight, growPane, shrinkPane, settings
    case sidebar
    case galaxyPrevious, galaxyNext, galaxyClose, composerSend, composerNewline

    var scope: Scope {
        switch self {
        case .galaxyPrevious, .galaxyNext, .galaxyClose: .galaxy
        case .composerSend, .composerNewline: .composer
        default: .workspace
        }
    }

    var binding: KeyboardShortcut {
        switch self {
        case .newChat: KeyboardShortcut("n", modifiers: .command)
        case .newWorkTab: KeyboardShortcut("t", modifiers: .command)
        case .newWindow: KeyboardShortcut("n", modifiers: [.shift, .command])
        case .newFile: KeyboardShortcut("n", modifiers: [.option, .command])
        case .openProject: KeyboardShortcut("o", modifiers: .command)
        case .quickOpen: KeyboardShortcut("p", modifiers: .command)
        case .save: KeyboardShortcut("s", modifiers: .command)
        case .find: KeyboardShortcut("f", modifiers: .command)
        case .goToLine: KeyboardShortcut("g", modifiers: .control)
        case .completeCode: KeyboardShortcut(.space, modifiers: .control)
        case .format: KeyboardShortcut("f", modifiers: [.shift, .option])
        case .commandDeck: KeyboardShortcut("k", modifiers: [.shift, .command])
        case .focusField: KeyboardShortcut("f", modifiers: [.shift, .command])
        case .memory: KeyboardShortcut("g", modifiers: [.option, .command])
        case .chooseModel: KeyboardShortcut("m", modifiers: [.shift, .command])
        case .projectTools: KeyboardShortcut("p", modifiers: [.shift, .command])
        case .sideChat: KeyboardShortcut("s", modifiers: [.option, .command])
        case .send: KeyboardShortcut(.return, modifiers: .command)
        case .browserLocation: KeyboardShortcut("l", modifiers: .command)
        case .browserBack: KeyboardShortcut("[", modifiers: .command)
        case .browserForward: KeyboardShortcut("]", modifiers: .command)
        case .closeFile: KeyboardShortcut("w", modifiers: [.option, .command])
        case .nextPane: KeyboardShortcut("]", modifiers: [.option, .command])
        case .previousPane: KeyboardShortcut("[", modifiers: [.option, .command])
        case .nextWorkTab: KeyboardShortcut("]", modifiers: [.shift, .option, .command])
        case .previousWorkTab: KeyboardShortcut("[", modifiers: [.shift, .option, .command])
        case .snapLeft: KeyboardShortcut(.leftArrow, modifiers: [.shift, .option, .command])
        case .snapRight: KeyboardShortcut(.rightArrow, modifiers: [.shift, .option, .command])
        case .splitBelow: KeyboardShortcut(.downArrow, modifiers: [.shift, .option, .command])
        case .toggleMaximize: KeyboardShortcut(.upArrow, modifiers: [.shift, .option, .command])
        case .popOut: KeyboardShortcut("u", modifiers: [.option, .command])
        case .closePane: KeyboardShortcut("w", modifiers: [.shift, .command])
        case .movePaneLeft: KeyboardShortcut("[", modifiers: [.control, .command])
        case .movePaneRight: KeyboardShortcut("]", modifiers: [.control, .command])
        // Command–Option–equals/minus are macOS Accessibility Zoom shortcuts.
        case .growPane: KeyboardShortcut("=", modifiers: [.control, .command])
        case .shrinkPane: KeyboardShortcut("-", modifiers: [.control, .command])
        case .settings: KeyboardShortcut(",", modifiers: .command)
        case .sidebar: KeyboardShortcut("s", modifiers: [.control, .command])
        case .galaxyPrevious: KeyboardShortcut("k", modifiers: .command)
        case .galaxyNext: KeyboardShortcut("j", modifiers: .command)
        case .galaxyClose: KeyboardShortcut(.escape, modifiers: [])
        case .composerSend: KeyboardShortcut(.return, modifiers: [])
        case .composerNewline: KeyboardShortcut(.return, modifiers: .shift)

        }
    }

    var appKitModifiers: NSEvent.ModifierFlags {
        let modifiers = binding.modifiers
        var flags: NSEvent.ModifierFlags = []
        if modifiers.contains(.control) { flags.insert(.control) }
        if modifiers.contains(.option) { flags.insert(.option) }
        if modifiers.contains(.shift) { flags.insert(.shift) }
        if modifiers.contains(.command) { flags.insert(.command) }
        return flags
    }

    var hint: String {
        let shortcut = binding
        let modifiers = shortcut.modifiers
        let key: String = switch shortcut.key {
        case .return: "Return"
        case .space: "Space"
        case .escape: "Escape"
        case .leftArrow: "←"
        case .rightArrow: "→"
        case .upArrow: "↑"
        case .downArrow: "↓"
        default: String(shortcut.key.character).uppercased()
        }
        let glyphs: [(EventModifiers, String)] = [(.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
        return glyphs.compactMap { modifiers.contains($0.0) ? $0.1 : nil }.joined() + key
    }
}

enum WorkspacePaneCommand: String {
    case moveLeft = "Move Pane Left"
    case moveRight = "Move Pane Right"
    case grow = "Grow Pane"
    case shrink = "Shrink Pane"

    var shortcut: KeyboardShortcut {
        switch self {
        case .moveLeft: WorkspaceShortcut.movePaneLeft.binding
        case .moveRight: WorkspaceShortcut.movePaneRight.binding
        case .grow: WorkspaceShortcut.growPane.binding
        case .shrink: WorkspaceShortcut.shrinkPane.binding
        }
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
            .init(title: "New Chat", shortcut: .newChat, isEnabled: workspace.canCreateChat) { [weak workspace] in workspace?.createChat() },
            sideChatAction(for: workspace),
            .init(title: "New Window", shortcut: .newWindow, run: openNewWindow),
            .init(title: "New File", shortcut: .newFile, isEnabled: workspace.canCreateNewFile) { [weak workspace] in workspace?.createNewFile() },
            .init(title: "New Folder…", isEnabled: workspace.canUseDeckProjectActions) { [weak workspace] in
                workspace?.requestDeckProjectAction(.newFolder)
            },
            .init(title: "Open Project", shortcut: .openProject, isEnabled: workspace.projects?.canChooseFolder == true) { [weak workspace] in workspace?.openProject() },
            .init(title: "Quick Open File", shortcut: .quickOpen,
                  isEnabled: workspace.isNewTabPagePresented ? workspace.canOpenFilesFromNewTab : workspace.canPresentQuickOpen) { [weak workspace] in
                if workspace?.isNewTabPagePresented == true { workspace?.openFilesFromNewTab() }
                else { workspace?.presentQuickOpen() }
            },
            .init(title: workspace.focusedDocumentSaveTitle, shortcut: .save, isEnabled: workspace.canSaveFocusedDocument) { [weak workspace] in workspace?.saveFocusedDocument() },
            .init(title: "Find in Document", shortcut: .find, isEnabled: workspace.canFindFocusedDocument) { [weak workspace] in workspace?.findFocusedDocument() },
            .init(title: "Search Workspace Contents", isEnabled: workspace.canUseDeckProjectActions) { [weak workspace] in
                workspace?.requestDeckProjectAction(.searchContents)
            },
            .init(title: "Search Workspace Symbols", isEnabled: workspace.canUseDeckProjectActions) { [weak workspace] in
                workspace?.requestDeckProjectAction(.searchSymbols)
            },
            .init(title: "Choose Model…", shortcut: .chooseModel, isEnabled: workspace.canChooseFocusedChatModel) { [weak workspace] in
                workspace?.requestFocusedChatModelChooser()
            },
            .init(title: "Project Tools…", shortcut: .projectTools, isEnabled: workspace.canOpenFocusedProjectTools) { [weak workspace] in
                workspace?.requestFocusedProjectTools()
            },
            .init(title: "Show Problems", isEnabled: workspace.canShowFocusedProblems) { [weak workspace] in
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
            .init(title: workspace.focusFieldActionTitle, shortcut: .focusField, isEnabled: workspace.canInteractWithWorkPanel) { [weak workspace] in
                workspace?.toggleFocusField()
            },
            .init(title: "Go to Line", shortcut: .goToLine, isEnabled: workspace.canGoToLineInFocusedDocument) { [weak workspace] in workspace?.goToLineInFocusedDocument() },
            .init(title: "Format Active Document", shortcut: .format, isEnabled: workspace.canFormatFocusedDocument) { [weak workspace] in
                workspace?.formatFocusedDocument()
            },
            .init(title: "Focus Next Pane", shortcut: .nextPane) { [weak workspace] in workspace?.focusNextPane() },
            .init(title: "Focus Previous Pane", shortcut: .previousPane) { [weak workspace] in workspace?.focusPreviousPane() },
            .init(title: "Settings", shortcut: .settings) { openSettings(nil) },
        ]
        actions += NativeSettingsTab.availableTabs.map { tab in
            .init(title: tab == .account ? "Profile and Account Settings" : "\(tab.title) Settings") { openSettings(tab) }
        }
        actions += NavigationDestination.allCases.map { destination in
            .init(title: "Show \(destination.title)", shortcut: destination == .memory ? .memory : nil) { [weak workspace] in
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

    @MainActor private static func sideChatAction(for workspace: WorkspaceStore?) -> WorkspaceDeckAction {
        let paneID = workspace?.displayedSideChatSource
        let isEnabled = paneID.map { workspace?.canOpenSideChat(from: $0) == true } ?? false
        return .init(title: "Ask in Side Chat", shortcut: .sideChat, isEnabled: isEnabled) { [weak workspace] in
            guard let workspace, let paneID, workspace.displayedSideChatSource == paneID,
                  workspace.canOpenSideChat(from: paneID) else { return }
            if workspace.isNewTabPagePresented { workspace.setNewTabPagePresented(false) }
            workspace.openSideChat(from: paneID)
        }
    }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Chat") { workspace?.createChat() }
                .keyboardShortcut(WorkspaceShortcut.newChat.binding)
                .disabled(workspace?.canCreateChat != true)
            Button("New Work Tab") { workspace?.requestNewWorkTab() }
                .keyboardShortcut(WorkspaceShortcut.newWorkTab.binding)
                .disabled(workspace?.destination.paneKind == nil || workspace?.maximizedPaneID != nil
                    || workspace?.canInteractWithWorkPanel != true)
            Button("New Window") { openWindow(id: "workspace", value: UUID()) }
                .keyboardShortcut(WorkspaceShortcut.newWindow.binding)
            Button("New File") { workspace?.createNewFile() }
                .keyboardShortcut(WorkspaceShortcut.newFile.binding)
                .disabled(workspace?.canCreateNewFile != true)
            Button("Open Project…") { workspace?.openProject() }
                .keyboardShortcut(WorkspaceShortcut.openProject.binding)
                .disabled(workspace?.projects?.canChooseFolder != true || workspace?.hasPendingConfirmation == true)
            Button("Quick Open…") {
                if workspace?.isNewTabPagePresented == true { workspace?.openFilesFromNewTab() }
                else { workspace?.presentQuickOpen() }
            }
            .keyboardShortcut(WorkspaceShortcut.quickOpen.binding)
            .disabled(workspace.map { $0.isNewTabPagePresented ? $0.canOpenFilesFromNewTab : $0.canPresentQuickOpen } != true)
        }
        CommandGroup(replacing: .saveItem) {
            Button(workspace?.focusedDocumentSaveTitle ?? "Save") { workspace?.saveFocusedDocument() }
                .keyboardShortcut(WorkspaceShortcut.save.binding)
                .disabled(workspace?.canSaveFocusedDocument != true)
        }
        CommandGroup(after: .textEditing) {
            Button("Find…") { workspace?.findFocusedDocument() }
                .keyboardShortcut(WorkspaceShortcut.find.binding)
                .disabled(workspace?.canFindFocusedDocument != true)
            Button("Go to Line…") { workspace?.goToLineInFocusedDocument() }
                .keyboardShortcut(WorkspaceShortcut.goToLine.binding)
                .disabled(workspace?.canGoToLineInFocusedDocument != true)
            Button("Complete Code") { workspace?.completeFocusedDocument() }
                .keyboardShortcut(WorkspaceShortcut.completeCode.binding)
                .disabled(workspace?.canCompleteFocusedDocument != true)
            Button("Format Document") { workspace?.formatFocusedDocument() }
                .keyboardShortcut(WorkspaceShortcut.format.binding)
                .disabled(workspace?.canFormatFocusedDocument != true)
                .help(workspace?.focusedDocumentFormatUnavailableReason ?? "Format the active document without AI")
        }
        CommandMenu("Workspace") {
            Button("Command Deck…") { showCommandDeck() }
                .keyboardShortcut(WorkspaceShortcut.commandDeck.binding)
                .disabled(workspace?.canPresentCommandDeck != true)
            Button(workspace?.focusFieldActionTitle ?? "Enter Focus Field") { workspace?.toggleFocusField() }
                .keyboardShortcut(WorkspaceShortcut.focusField.binding)
                .disabled(workspace?.canInteractWithWorkPanel != true)
            NativeAgentRunStopMenuItem(coordinator: agentRunStop,
                quitCoordinator: quitCoordinator)
            Divider()
            ForEach(NavigationDestination.allCases) { destination in
                if destination == .memory {
                    Button(destination.title) { workspace?.select(destination) }
                        .keyboardShortcut(WorkspaceShortcut.memory.binding)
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
            let sideChat = Self.sideChatAction(for: workspace)
            Button("Choose Model…") { workspace?.requestFocusedChatModelChooser() }
                .keyboardShortcut(WorkspaceShortcut.chooseModel.binding)
                .disabled(workspace?.canChooseFocusedChatModel != true)
            Button("Project Tools…") { workspace?.requestFocusedProjectTools() }
                .keyboardShortcut(WorkspaceShortcut.projectTools.binding)
                .disabled(workspace?.canOpenFocusedProjectTools != true)
            Button(sideChat.title) { sideChat.run() }
                .keyboardShortcut(WorkspaceShortcut.sideChat.binding)
                .disabled(!sideChat.isEnabled)
            Button("Reopen Side Chat") { workspace?.reopenLastSideChat() }
                .disabled(workspace?.canReopenLastSideChat != true)
            Divider()
            Button("Send Message") { workspace?.sendFocusedChat() }
                .keyboardShortcut(WorkspaceShortcut.send.binding)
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
            if workspace?.isSelectingChats != true {
                Button("Rename Selected Chat…") { workspace?.requestFocusedChatRename() }
                    .disabled(workspace?.canManageFocusedChat != true)
            }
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
                .keyboardShortcut(WorkspaceShortcut.browserLocation.binding)
                .disabled(workspace?.canFocusActiveBrowserAddress != true)
            Divider()
            Button("Back") { workspace?.activeBrowserGoBack() }
                .keyboardShortcut(WorkspaceShortcut.browserBack.binding)
                .disabled(workspace?.canActiveBrowserGoBack != true)
            Button("Forward") { workspace?.activeBrowserGoForward() }
                .keyboardShortcut(WorkspaceShortcut.browserForward.binding)
                .disabled(workspace?.canActiveBrowserGoForward != true)
        }
        CommandMenu("Pane") {
            Button(workspace?.isWorkPanelShown == true ? "Hide Work Panel" : "Show Work Panel") {
                workspace?.setPanelCollapsed(workspace?.isWorkPanelShown == true)
            }
            .disabled(workspace?.canToggleWorkPanel != true)
            Divider()
            Button("Close File Tab") {
                workspace?.requestFocusedTabClose()
            }
            .keyboardShortcut(WorkspaceShortcut.closeFile.binding)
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
                .keyboardShortcut(WorkspaceShortcut.nextPane.binding)
                .disabled(workspace == nil)
            Button("Focus Previous Pane") { workspace?.focusPreviousPane() }
                .keyboardShortcut(WorkspaceShortcut.previousPane.binding)
                .disabled(workspace?.canChangeWorkPanelPresentation != true)
            Button("Next Work Tab") { workspace?.selectNextWorkTab() }
                .keyboardShortcut(WorkspaceShortcut.nextWorkTab.binding)
                .disabled(workspace?.canChangeWorkPanelPresentation != true || workspace?.layout.workTabs.isEmpty != false)
            Button("Previous Work Tab") { workspace?.selectPreviousWorkTab() }
                .keyboardShortcut(WorkspaceShortcut.previousWorkTab.binding)
                .disabled(workspace?.canChangeWorkPanelPresentation != true || workspace?.layout.workTabs.isEmpty != false)
            paneButton(.moveLeft)
            paneButton(.moveRight)
            Divider()
            Button("Snap Pane Left") {
                if let workspace { workspace.usePaneAsPrimary(workspace.layout.focusedPaneID) }
            }
            .keyboardShortcut(WorkspaceShortcut.snapLeft.binding)
            .disabled(workspace?.layout.workTabs.isEmpty != false || workspace?.canInteractWithWorkPanel != true)
            Button("Snap Pane Right") {
                if let workspace { workspace.snapPaneRight(workspace.layout.focusedPaneID) }
            }
            .keyboardShortcut(WorkspaceShortcut.snapRight.binding)
            .disabled(workspace?.layout.workTabs.isEmpty != false || workspace?.canInteractWithWorkPanel != true)
            Button(workspace?.layout.splitPaneID != nil && workspace?.layout.splitPaneID == workspace?.layout.focusedPaneID
                   ? "Dock as Tab" : "Split Pane Below") {
                if let workspace { workspace.toggleWorkbenchSplit(workspace.layout.focusedPaneID) }
            }
            .keyboardShortcut(WorkspaceShortcut.splitBelow.binding)
            .disabled((workspace?.layout.workTabs.count ?? 0) < 2 ||
                workspace?.layout.workPanel.primaryPaneID == workspace?.layout.focusedPaneID ||
                workspace?.canInteractWithWorkPanel != true)
            Button(workspace?.maximizedPaneID == nil ? "Maximize Pane" : "Restore Pane") {
                if let workspace { workspace.togglePaneMaximized(workspace.layout.focusedPaneID) }
            }
            .keyboardShortcut(WorkspaceShortcut.toggleMaximize.binding)
            .disabled(workspace?.canInteractWithWorkPanel != true)
            Button(workspace.flatMap { $0.layout.poppedPanes[$0.layout.focusedPaneID] } == nil ? "Pop Out Pane" : "Redock Pane") {
                if let workspace { workspace.togglePanePopOut(workspace.layout.focusedPaneID) }
            }
            .keyboardShortcut(WorkspaceShortcut.popOut.binding)
            .disabled(workspace?.canInteractWithWorkPanel != true)
            paneButton(.grow)
            paneButton(.shrink)
            Divider()
            Button("Close Pane") {
                if let workspace { workspace.requestClose(workspace.layout.focusedPaneID) }
            }
            .keyboardShortcut(WorkspaceShortcut.closePane.binding)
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
