import AppKit
import FusionCore
import Observation

/// Keeps Settings actions bound to the last key workspace window, even while Settings has focus.
@MainActor @Observable
final class NativeSettingsWorkspaceRouter {
    private final class Registration {
        weak var window: NSWindow?
        weak var workspace: WorkspaceStore?
        let keyObserver: NSObjectProtocol

        init(window: NSWindow, workspace: WorkspaceStore, keyObserver: NSObjectProtocol) {
            self.window = window
            self.workspace = workspace
            self.keyObserver = keyObserver
        }
    }

    @ObservationIgnored private var registrations: [ObjectIdentifier: Registration] = [:]
    private(set) var requestedSettingsTab: NativeSettingsTab?
    private(set) var activeWorkspaceID: ObjectIdentifier?

    func requestSettingsTab(_ tab: NativeSettingsTab) { requestedSettingsTab = tab }
    func consumeSettingsTab() -> NativeSettingsTab? {
        defer { requestedSettingsTab = nil }
        return requestedSettingsTab
    }
    private(set) var pendingFolderAccessWorkspaceID: ObjectIdentifier?

    var extensionProject: NativeChatProjectReference? {
        guard let activeWorkspaceID, let workspace = registrations[activeWorkspaceID]?.workspace,
              !workspace.isClosed, workspace.projects?.selection != nil else { return nil }
        return workspace.selectedChatProject
    }

    var canManageFolderAccess: Bool {
        guard pendingFolderAccessWorkspaceID == nil,
              let activeWorkspaceID,
              let registration = registrations[activeWorkspaceID],
              let window = registration.window, window.isVisible, window.attachedSheet == nil,
              let workspace = registration.workspace, !workspace.isClosed,
              !workspace.hasPendingConfirmation else { return false }
        return workspace.projects?.canChooseFolder == true
    }

    func register(window: NSWindow, workspace: WorkspaceStore) {
        let id = ObjectIdentifier(workspace)
        if registrations[id]?.window === window {
            if window.isKeyWindow { activeWorkspaceID = id }
            return
        }
        unregister(workspace: workspace)
        let observer = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main
        ) { [weak self, weak window, weak workspace] _ in
            MainActor.assumeIsolated {
                guard let self, let window, let workspace,
                      self.registrations[ObjectIdentifier(workspace)]?.window === window else { return }
                self.activeWorkspaceID = ObjectIdentifier(workspace)
            }
        }
        registrations[id] = Registration(window: window, workspace: workspace, keyObserver: observer)
        if window.isKeyWindow { activeWorkspaceID = id }
    }

    func unregister(workspace: WorkspaceStore) {
        let id = ObjectIdentifier(workspace)
        if let registration = registrations.removeValue(forKey: id) {
            NotificationCenter.default.removeObserver(registration.keyObserver)
        }
        if activeWorkspaceID == id { activeWorkspaceID = nil }
        if pendingFolderAccessWorkspaceID == id { pendingFolderAccessWorkspaceID = nil }
    }

    @discardableResult
    func requestFolderAccess() -> Bool {
        guard canManageFolderAccess, let activeWorkspaceID,
              let window = registrations[activeWorkspaceID]?.window else { return false }
        window.makeKeyAndOrderFront(nil)
        pendingFolderAccessWorkspaceID = activeWorkspaceID
        return true
    }

    func isShowingFolderAccess(for workspace: WorkspaceStore) -> Bool {
        pendingFolderAccessWorkspaceID == ObjectIdentifier(workspace)
    }

    @discardableResult
    func openProjectFromSetupGuide() -> Bool {
        guard canManageFolderAccess, let activeWorkspaceID,
              let registration = registrations[activeWorkspaceID],
              let window = registration.window, let workspace = registration.workspace else { return false }
        window.makeKeyAndOrderFront(nil)
        workspace.openProject()
        return true
    }

    func dismissFolderAccess(for workspace: WorkspaceStore) {
        guard isShowingFolderAccess(for: workspace) else { return }
        pendingFolderAccessWorkspaceID = nil
        if let intent = workspace.pendingProjectForget { workspace.cancelProjectForget(intent.id) }
    }
}
