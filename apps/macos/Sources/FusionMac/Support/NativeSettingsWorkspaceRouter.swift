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

    private final class PhoneChatWorkspace {
        let workspace: WorkspaceStore
        let linkID: String
        let chatID: String
        let projectID: String
        let library: NativeChatLibraryService
        let retire: @MainActor () -> Void
        var activeRun: UUID?

        init(workspace: WorkspaceStore, request: NativePhoneRunRequest, library: NativeChatLibraryService,
             retire: @escaping @MainActor () -> Void) {
            self.workspace = workspace
            linkID = request.linkID
            chatID = request.chatID
            projectID = request.projectID
            self.library = library
            self.retire = retire
        }
    }

    @ObservationIgnored private var registrations: [ObjectIdentifier: Registration] = [:]
    @ObservationIgnored private var openWorkspaceForNotification: (@MainActor () -> Void)?
    @ObservationIgnored private var pendingNotificationChat: (ownerID: LocalProfileID, threadID: UUID)?
    @ObservationIgnored private var notificationReopenRequested = false
    @ObservationIgnored private let activateForNotification: @MainActor () -> Void
    private(set) var requestedSettingsTab: NativeSettingsTab?
    private(set) var activeWorkspaceID: ObjectIdentifier?
    private var phoneWorkspaces: [UUID: PhoneChatWorkspace] = [:]
    @ObservationIgnored private var phoneWorkspaceCount = 0
    @ObservationIgnored private let resolvePhoneProjectReference: @MainActor (ProjectGrantRecord) async throws -> NativeChatProjectReference

    init(activateForNotification: @escaping @MainActor () -> Void = {
        NSApp.activate(ignoringOtherApps: true)
    }, openWorkspaceForNotification: (@MainActor () -> Void)? = nil,
         resolvePhoneProjectReference: @escaping @MainActor (ProjectGrantRecord) async throws -> NativeChatProjectReference =
            NativeSettingsWorkspaceRouter.phoneProjectReference) {
        self.activateForNotification = activateForNotification
        self.openWorkspaceForNotification = openWorkspaceForNotification
        self.resolvePhoneProjectReference = resolvePhoneProjectReference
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

    private var skillChatRegistration: Registration? {
        guard let activeWorkspaceID, let registration = registrations[activeWorkspaceID],
              registration.window?.isVisible == true, let workspace = registration.workspace,
              !workspace.isClosed, workspace.canCreateChat else { return nil }
        return registration
    }
    var canCreateSkillInChat: Bool { skillChatRegistration != nil }

    /// Opens a new chat with "Create a skill" picked. The user still writes and sends the message.
    func createSkillInChat(_ creator: NativeSkill) {
        guard let registration = skillChatRegistration else { return }
        registration.workspace?.createChat(picking: creator)
        registration.window?.makeKeyAndOrderFront(nil)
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

    func phoneReviewWorkspace(in workspace: WorkspaceStore) -> WorkspaceStore? {
        guard let threadID = workspace.focusedChatThreadID, workspace.isShowingNotificationChat(threadID),
              let background = phoneWorkspaces[threadID]?.workspace, background.notificationOwnerID == workspace.notificationOwnerID,
              background.linkedPhoneReviewOwner != nil else { return nil }
        return background
    }

    func pendingPhoneReview(in workspace: WorkspaceStore) -> UUID? {
        guard activeWorkspaceID == ObjectIdentifier(workspace) else { return nil }
        return phoneWorkspaces.keys.sorted(by: { $0.uuidString < $1.uuidString }).first { threadID in
            guard threadID != workspace.focusedChatThreadID, let background = phoneWorkspaces[threadID]?.workspace else { return false }
            return background.notificationOwnerID == workspace.notificationOwnerID && background.linkedPhoneReviewOwner != nil
        }
    }

    func startPhoneRun(_ request: NativePhoneRunRequest, profileID: LocalProfileID,
                       projectServices: NativeProjectServices, library: NativeChatLibraryService,
                       host: NativeDeviceLinkHost, quit: NativeQuitCoordinator, agentStop: NativeAgentRunStopCoordinator,
                       notifications: NativeChatNotificationCoordinator,
                       makeWorkspace: @MainActor (NativeChatLibraryService, NativeProjectServices) -> WorkspaceStore,
                       isCurrent: @escaping @MainActor () -> Bool) async throws -> NativePhoneRunHandle {
        guard isCurrent(), !agentStop.isStopping, library.ownerID == profileID, !request.linkID.isEmpty else {
            throw NativePhoneRunAdmissionError(.deviceOff)
        }
        guard let rawID = UUID(uuidString: request.projectID), rawID.uuidString.lowercased() == request.projectID,
              let grant = try await Self.phoneGrants(profileID: profileID, projectServices: projectServices)
                .first(where: { $0.id.rawValue == rawID }) else {
            throw NativePhoneRunAdmissionError(.projectUnavailable)
        }
        let reference = try await resolvePhoneProjectReference(grant)
        guard isCurrent() else { throw NativePhoneRunAdmissionError(.deviceOff) }
        let mapped = request.threadID ?? request.legacyThreadID.flatMap {
            library.thread(id: $0)?.project?.key == reference.key ? $0 : nil
        }
        if let mapped, library.hasRunningResponse(threadID: mapped) {
            throw NativePhoneRunAdmissionError(.runBusy)
        }

        let chat: PhoneChatWorkspace
        let retained = mapped.flatMap { phoneWorkspaces[$0] }
        if let retained {
            guard retained.activeRun == nil else { throw NativePhoneRunAdmissionError(.runBusy) }
            guard retained.linkID == request.linkID, retained.chatID == request.chatID,
                  retained.projectID == request.projectID,
                  retained.library === library else { throw NativePhoneRunAdmissionError(.projectUnavailable) }
            chat = retained
        } else {
            guard phoneWorkspaceCount < 48 else {
                throw NativePhoneRunAdmissionError(.deviceOff,
                    localNotice: "Archive a linked chat before opening another.")
            }
            let workspace = makeWorkspace(library, projectServices)
            guard let projects = workspace.projects else {
                _ = workspace.finishNativeClose()
                throw NativePhoneRunAdmissionError(.projectUnavailable)
            }
            chat = retainPhoneWorkspace(workspace, windowID: projects.windowID, request: request, library: library,
                                        quit: quit, agentStop: agentStop)
        }
        let workspace = chat.workspace
        let run = UUID()
        chat.activeRun = run
        let finish: @MainActor () -> Void = { [weak chat] in
            guard let chat, chat.activeRun == run else { return }
            chat.activeRun = nil
            chat.workspace.releaseLinkedPhoneRunAccess()
        }
        do {
            guard let projects = workspace.projects else { throw NativePhoneRunAdmissionError(.projectUnavailable) }
            if retained == nil {
                guard await projects.restoreProject(reference, grantID: grant.id) else {
                    throw NativePhoneRunAdmissionError(.projectUnavailable)
                }
            } else {
                guard let selection = projects.selection, Self.matches(selection, grant: grant),
                      (try? await projectServices.access.projectURL(for: selection)) != nil else {
                    if let mapped { retirePhoneChat(mapped) }
                    throw NativePhoneRunAdmissionError(.projectUnavailable)
                }
            }
            let mayContinue: @MainActor () -> Bool = { [weak chat, weak projects, weak quit] in
                guard isCurrent(), let chat, chat.activeRun == run, let projects, let quit, !quit.isQuitting,
                      !chat.workspace.isClosed, projectServices.recoveryState == .idle,
                      let selection = projects.selection else { return false }
                return Self.matches(selection, grant: grant) && chat.workspace.selectedChatProject?.key == reference.key
            }
            guard mayContinue() else { throw NativePhoneRunAdmissionError(.projectUnavailable) }

            let handle = try await workspace.startLinkedPhoneRun(request, isCurrent: mayContinue, decideLocally: {
                [weak host] threadID, approvalID, allow in
                host?.authorizeLocalApproval(threadID: threadID, approvalID: approvalID, allow: allow) == true
            }, onApproval: { [weak notifications, weak workspace] threadID, id in
                Task { @MainActor in
                    await notifications?.notify(kind: .approval, ownerID: profileID, threadID: threadID,
                        eventID: id.uuidString.lowercased(), stillCurrent: {
                            guard mayContinue(), let owner = workspace?.linkedPhoneReviewOwner else { return false }
                            return owner.pendingReview?.id == id || owner.pendingCommandReview?.id == id ||
                                owner.pendingExternalActionReview?.id == id
                        })
                }
            }, onFinish: finish)
            guard mayContinue() else {
                handle.stop()
                throw NativePhoneRunAdmissionError(.deviceOff)
            }
            if let owner = phoneWorkspaces[handle.threadID], owner !== chat {
                handle.stop()
                throw NativePhoneRunAdmissionError(.runBusy)
            }
            if retained == nil {
                phoneWorkspaces[handle.threadID] = chat
                observePhoneChat(chat, threadID: handle.threadID, reference: reference, projectServices: projectServices)
            }
            var started = false
            let abandonAdmission: @MainActor () -> Void = { [weak self, weak chat] in
                handle.stop()
                finish()
                guard retained == nil, let self, let chat, self.phoneWorkspaces[handle.threadID] === chat else { return }
                self.retirePhoneChat(handle.threadID)
            }
            return .init(threadID: handle.threadID, events: handle.events, decide: handle.decide,
                stop: {
                    if started { handle.stop() } else { abandonAdmission() }
                }, begin: {
                    do {
                        guard !agentStop.isStopping else { throw NativePhoneRunAdmissionError(.deviceOff) }
                        try handle.begin()
                        started = true
                    } catch {
                        abandonAdmission()
                        throw error
                    }
                }, modelName: handle.modelName)
        } catch {
            finish()
            if retained == nil { chat.retire() }
            throw error
        }
    }

    private func retainPhoneWorkspace(_ workspace: WorkspaceStore, windowID: UUID, request: NativePhoneRunRequest,
                                      library: NativeChatLibraryService, quit: NativeQuitCoordinator,
                                      agentStop: NativeAgentRunStopCoordinator) -> PhoneChatWorkspace {
        phoneWorkspaceCount += 1
        let quitID = quit.register(id: windowID, owner: workspace,
            refusalReason: { [weak workspace] in workspace?.nativeQuitRefusalReason },
            prepareForUpdate: { [weak workspace] in workspace?.prepareForNativeUpdate() },
            prepare: { [weak workspace] in workspace?.prepareForNativeQuit() })
        let stopID = agentStop.register(id: windowID, owner: workspace,
            isActive: { [weak workspace] in workspace?.hasActiveAgentRuns == true },
            begin: { [weak workspace] in workspace?.beginAgentRunStop() },
            drain: { [weak workspace] in await workspace?.drainAgentRunStop() ?? true },
            end: { [weak workspace] in workspace?.endAgentRunStop() })
        var retired = false
        return PhoneChatWorkspace(workspace: workspace, request: request, library: library) {
            [weak self, weak workspace, quit, weak agentStop] in
            guard !retired, let workspace else { return }
            retired = true
            self?.phoneWorkspaceCount -= 1
            _ = workspace.finishNativeClose()
            agentStop?.unregister(id: windowID, registrationID: stopID)
            quit.retainClosedWindow(id: windowID, registrationID: quitID, owner: workspace) {
                await workspace.finishClosedWindowCleanup()
            }
        }
    }

    private func observePhoneChat(_ chat: PhoneChatWorkspace, threadID: UUID, reference: NativeChatProjectReference,
                                  projectServices: NativeProjectServices) {
        let current = withObservationTracking {
            chat.library.state == .ready && !chat.library.archivedChatIDs.contains(threadID) &&
                chat.library.thread(id: threadID)?.project?.key == reference.key &&
                projectServices.recoveryState == .idle && chat.workspace.canRetainLinkedPhoneProject(threadID: threadID)
        } onChange: { [weak self, weak chat, weak projectServices] in
            Task { @MainActor in
                guard let self, let chat, let projectServices, self.phoneWorkspaces[threadID] === chat else { return }
                self.observePhoneChat(chat, threadID: threadID, reference: reference, projectServices: projectServices)
            }
        }
        if !current { retirePhoneChat(threadID) }
    }

    func endPhoneChatAccess(_ end: NativePhoneChatAccessEnd) {
        let retired = phoneWorkspaces.filter { _, chat in
            switch end {
            case .all: true
            case .link(let id): chat.linkID == id
            case .project(let id): chat.projectID == id
            }
        }
        for threadID in retired.keys { retirePhoneChat(threadID) }
    }

    private func retirePhoneChat(_ threadID: UUID) {
        guard let chat = phoneWorkspaces.removeValue(forKey: threadID) else { return }
        chat.activeRun = nil
        chat.retire()
    }

    static func phoneProjects(profileID: LocalProfileID, projectServices: NativeProjectServices) async throws
        -> [NativeDeviceLinkHost.ProjectChoice] {
        try await phoneGrants(profileID: profileID, projectServices: projectServices).compactMap { grant in
            guard let name = phoneProjectName(grant.displayName) else { return nil }
            return .init(id: grant.id.rawValue.uuidString.lowercased(), name: name, isAllowed: false)
        }
    }

    private static func phoneGrants(profileID: LocalProfileID, projectServices: NativeProjectServices) async throws
        -> [ProjectGrantRecord] {
        guard projectServices.recoveryState == .idle else { throw NativePhoneRunAdmissionError(.projectUnavailable) }
        let grants = try await projectServices.access.rememberedGrants()
        guard projectServices.recoveryState == .idle else { throw NativePhoneRunAdmissionError(.projectUnavailable) }
        return grants.filter {
            $0.ownerID == profileID && $0.mode == .readWrite && $0.allowsAgentReading &&
                phoneProjectName($0.displayName) != nil
        }
    }

    private static func phoneProjectName(_ label: String) -> String? {
        guard label != ".", label != "..", !label.contains("/"), !label.contains("\\"),
              !label.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        var name = ""
        var size = 0
        for character in label {
            size += character.utf8.count
            if size > 96 { break }
            name.append(character)
        }
        return name.isEmpty ? nil : name
    }

    private static func phoneProjectReference(_ grant: ProjectGrantRecord) async throws -> NativeChatProjectReference {
        // Resolve the group key without opening a root. The window then validates
        // bookmark identity, live scope and exact grant revision independently.
        try await Task.detached(priority: .userInitiated) {
            guard let bookmark = try? SecurityScopedBookmarks().resolve(grant.bookmark),
                  !bookmark.isStale, bookmark.rootIdentity != nil,
                  let reference = NativeChatProjectReference.forFolder(bookmark.url, displayName: grant.displayName) else {
                throw NativePhoneRunAdmissionError(.projectUnavailable)
            }
            return reference
        }.value
    }

    private static func matches(_ selection: ProjectSelectionContext, grant: ProjectGrantRecord) -> Bool {
        selection.profileID == grant.ownerID && selection.grantID == grant.id &&
            selection.grantRevision == grant.revision && selection.persistence.isRemembered &&
            selection.allowsAgentReading && selection.allowsWorkingAgentAccess && selection.agentAccessIsCurrent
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
    func openProject() -> Bool {
        guard canManageFolderAccess, let activeWorkspaceID,
              let registration = registrations[activeWorkspaceID],
              let window = registration.window, let workspace = registration.workspace else { return false }
        window.makeKeyAndOrderFront(nil)
        workspace.openProject()
        return true
    }

    @discardableResult
    func openProjectFromSetupGuide() -> Bool {
        openProject()
    }

    func dismissFolderAccess(for workspace: WorkspaceStore) {
        guard isShowingFolderAccess(for: workspace) else { return }
        pendingFolderAccessWorkspaceID = nil
        if let intent = workspace.pendingProjectForget { workspace.cancelProjectForget(intent.id) }
    }
}
