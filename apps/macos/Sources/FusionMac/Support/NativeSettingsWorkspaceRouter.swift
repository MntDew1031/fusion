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
    @ObservationIgnored private var openWorkspaceForNotification: (@MainActor () -> Void)?
    @ObservationIgnored private var pendingNotificationChat: (ownerID: LocalProfileID, threadID: UUID)?
    @ObservationIgnored private var notificationReopenRequested = false
    @ObservationIgnored private let activateForNotification: @MainActor () -> Void
    private(set) var requestedSettingsTab: NativeSettingsTab?
    private(set) var activeWorkspaceID: ObjectIdentifier?

    init(activateForNotification: @escaping @MainActor () -> Void = {
        NSApp.activate(ignoringOtherApps: true)
    }, openWorkspaceForNotification: (@MainActor () -> Void)? = nil) {
        self.activateForNotification = activateForNotification
        self.openWorkspaceForNotification = openWorkspaceForNotification
    }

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

    func register(window: NSWindow, workspace: WorkspaceStore,
                  openWorkspace: (@MainActor () -> Void)? = nil) {
        if let openWorkspace { openWorkspaceForNotification = openWorkspace }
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
        notificationReopenRequested = false
        retryPendingNotificationChat(currentOwnerID: workspace.notificationOwnerID)
    }

    func unregister(workspace: WorkspaceStore) {
        let id = ObjectIdentifier(workspace)
        if let registration = registrations.removeValue(forKey: id) {
            NotificationCenter.default.removeObserver(registration.keyObserver)
        }
        if activeWorkspaceID == id { activeWorkspaceID = nil }
        if pendingFolderAccessWorkspaceID == id { pendingFolderAccessWorkspaceID = nil }
    }

    func openNotificationChat(ownerID: LocalProfileID, threadID: UUID,
                              currentOwnerID: LocalProfileID?) {
        guard currentOwnerID == nil || currentOwnerID == ownerID else { return }
        pendingNotificationChat = (ownerID, threadID)
        retryPendingNotificationChat(currentOwnerID: currentOwnerID)
    }

    func retryPendingNotificationChat(currentOwnerID: LocalProfileID?) {
        guard let pending = pendingNotificationChat else { return }
        guard let currentOwnerID else { return }
        guard currentOwnerID == pending.ownerID else {
            pendingNotificationChat = nil
            return
        }
        let matching = registrations.values.compactMap { registration -> Registration? in
            guard let workspace = registration.workspace, registration.window != nil,
                  workspace.canOpenNotificationChat(ownerID: pending.ownerID,
                                                    threadID: pending.threadID) else { return nil }
            return registration
        }
        if matching.isEmpty, registrations.values.contains(where: {
            $0.window != nil && $0.workspace?.isClosed == false &&
                $0.workspace?.notificationOwnerID == pending.ownerID
        }) { return }
        if let target = matching.first(where: { $0.workspace?.isShowingNotificationChat(pending.threadID) == true })
            ?? matching.first, let workspace = target.workspace, let window = target.window {
            activateForNotification()
            window.makeKeyAndOrderFront(nil)
            if workspace.isShowingNotificationChat(pending.threadID) {
                pendingNotificationChat = nil
            } else {
                workspace.selectChat(threadID: pending.threadID)
                if workspace.isShowingNotificationChat(pending.threadID) { pendingNotificationChat = nil }
            }
            return
        }
        guard !notificationReopenRequested, let openWorkspaceForNotification else { return }
        notificationReopenRequested = true
        activateForNotification()
        openWorkspaceForNotification()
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
