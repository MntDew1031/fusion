import AppKit
import FusionCore
import Observation

enum NativeSettingsModelLimitsScope: Equatable {
    case defaultForNewChats
    case chat(NativeChatModelSelectionKey)
    case unavailable

    var key: NativeChatModelSelectionKey? {
        if case .chat(let key) = self { return key }
        return nil
    }
}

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

    private final class ModelLimitsRequest {
        weak var workspace: WorkspaceStore?
        let workspaceID: ObjectIdentifier
        let key: NativeChatModelSelectionKey?

        init(workspace: WorkspaceStore, key: NativeChatModelSelectionKey?) {
            self.workspace = workspace
            workspaceID = ObjectIdentifier(workspace)
            self.key = key
        }
    }

    private final class PhoneChatWorkspace {
        let workspace: WorkspaceStore
        /// The device that continued this chat last.
        var linkID: String
        var chatID: String
        let projectID: String?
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
    private var requestedModelLimits: ModelLimitsRequest?
    private(set) var modelLimitsRequestID: UUID?
    private(set) var activeWorkspaceID: ObjectIdentifier? {
        didSet {
            guard let removal = settingsFolderRemoval, removal.workspace != activeWorkspaceID,
                  let owner = registrations[removal.workspace]?.workspace else { return }
            cancelFolderRemovalAfterWorkspaceChange(removal.id, for: owner)
        }
    }
    @ObservationIgnored private var settingsFolderRemoval: (workspace: ObjectIdentifier, id: UUID)?
    private(set) var folderRemovalWasCancelled = false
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
    func requestModelLimits(for key: NativeChatModelSelectionKey?, workspace: WorkspaceStore) {
        requestedModelLimits = ModelLimitsRequest(workspace: workspace, key: key)
        modelLimitsRequestID = UUID()
    }
    func clearModelLimitsRequest() { requestedModelLimits = nil; modelLimitsRequestID = nil }
    var modelLimitsScope: NativeSettingsModelLimitsScope {
        guard let request = requestedModelLimits else { return .defaultForNewChats }
        guard let registration = registrations[request.workspaceID],
              let window = registration.window, window.isVisible,
              let workspace = registration.workspace, workspace === request.workspace,
              !workspace.isClosed else { return .unavailable }
        guard let key = request.key else { return .defaultForNewChats }
        return workspace.ownsModelLimitsKey(key) ? .chat(key) : .unavailable
    }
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

    /// Settings keeps the last key workspace, never a fallback to another
    /// window or an account-wide union of saved grants.
    var folderAccessWorkspace: WorkspaceStore? {
        guard let activeWorkspaceID, let registration = registrations[activeWorkspaceID],
              registration.window?.isVisible == true,
              let workspace = registration.workspace, !workspace.isClosed,
              workspace.projects != nil else { return nil }
        return workspace
    }

    @discardableResult
    func addFolderFromSettings(for workspace: WorkspaceStore) -> Bool {
        guard folderAccessWorkspace === workspace, canManageFolderAccess,
              let activeWorkspaceID, let window = registrations[activeWorkspaceID]?.window else { return false }
        window.makeKeyAndOrderFront(nil)
        workspace.openProject()
        return workspace.projects?.isChoosingFolder == true
    }

    @discardableResult
    func removeFolderFromSettings(_ project: ProjectGrantRecord, for workspace: WorkspaceStore) -> Bool {
        guard folderAccessWorkspace === workspace, canManageFolderAccess,
              workspace.projects?.remembered.contains(project) == true else { return false }
        workspace.requestProjectForget(project)
        guard let removal = workspace.pendingProjectForget, removal.project == project else { return false }
        settingsFolderRemoval = (ObjectIdentifier(workspace), removal.id)
        folderRemovalWasCancelled = false
        return true
    }

    @discardableResult
    func confirmFolderRemovalFromSettings(_ id: UUID, for workspace: WorkspaceStore) -> Bool {
        guard workspace.pendingProjectForget?.id == id else { return false }
        guard folderAccessWorkspace === workspace else {
            cancelFolderRemovalAfterWorkspaceChange(id, for: workspace)
            return false
        }
        clearSettingsFolderRemoval(id, for: workspace)
        return workspace.confirmProjectForget(id) != nil
    }

    func cancelFolderRemovalFromSettings(_ id: UUID, for workspace: WorkspaceStore) {
        guard registrations[ObjectIdentifier(workspace)]?.workspace === workspace else { return }
        clearSettingsFolderRemoval(id, for: workspace)
        workspace.cancelProjectForget(id)
    }

    private func cancelFolderRemovalAfterWorkspaceChange(_ id: UUID, for workspace: WorkspaceStore) {
        clearSettingsFolderRemoval(id, for: workspace)
        guard workspace.pendingProjectForget?.id == id else { return }
        workspace.cancelProjectForget(id)
        folderRemovalWasCancelled = true
    }

    private func clearSettingsFolderRemoval(_ id: UUID, for workspace: WorkspaceStore) {
        if settingsFolderRemoval?.workspace == ObjectIdentifier(workspace), settingsFolderRemoval?.id == id {
            settingsFolderRemoval = nil
        }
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
        workspace.modelSettingsRouter = self
        if window.isKeyWindow { activeWorkspaceID = id }
        notificationReopenRequested = false
        retryPendingNotificationChat(currentOwnerID: workspace.notificationOwnerID)
    }

    func unregister(workspace: WorkspaceStore) {
        let id = ObjectIdentifier(workspace)
        if workspace.modelSettingsRouter === self { workspace.modelSettingsRouter = nil }
        if activeWorkspaceID == id { activeWorkspaceID = nil }
        if let registration = registrations.removeValue(forKey: id) {
            NotificationCenter.default.removeObserver(registration.keyObserver)
        }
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
                       macOwnerIsCurrent: (@MainActor () -> Bool)? = nil,
                       isCurrent: @escaping @MainActor () -> Bool) async throws -> NativePhoneRunHandle {
        guard isCurrent(), !agentStop.isStopping, library.ownerID == profileID, !request.linkID.isEmpty else {
            throw NativePhoneRunAdmissionError(.deviceOff)
        }
        guard let projectID = request.projectID else {
            return try await startProjectlessPhoneRun(request, profileID: profileID, projectServices: projectServices,
                library: library, quit: quit, agentStop: agentStop, makeWorkspace: makeWorkspace,
                macOwnerIsCurrent: macOwnerIsCurrent, isCurrent: isCurrent)
        }
        guard let rawID = UUID(uuidString: projectID), rawID.uuidString.lowercased() == projectID,
              let grant = try await Self.phoneGrants(profileID: profileID, projectServices: projectServices)
                .first(where: { $0.id.rawValue == rawID }) else {
            throw NativePhoneRunAdmissionError(.projectUnavailable)
        }
        let reference = try await resolvePhoneProjectReference(grant)
        guard isCurrent() else { throw NativePhoneRunAdmissionError(.deviceOff) }
        if request.namesChat {
            // The same answer for a chat that is unknown, archived, synced or in another project.
            guard let named = request.threadID, let heads = await library.linkedLibraryHeads(),
                  NativeLinkedLibraryCatalog.namedChat(named, inFolder: reference.key, profile: profileID,
                                                       heads: heads) != nil else {
                throw NativePhoneRunAdmissionError(library.isReady ? .chatUnavailable : .deviceOff)
            }
            guard isCurrent() else { throw NativePhoneRunAdmissionError(.deviceOff) }
        }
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
            guard request.namesChat || (retained.linkID == request.linkID && retained.chatID == request.chatID),
                  retained.projectID == request.projectID,
                  retained.library === library else { throw NativePhoneRunAdmissionError(.projectUnavailable) }
            retained.linkID = request.linkID
            retained.chatID = request.chatID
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
        var detached = false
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
                guard (detached ? macOwnerIsCurrent?() == true : isCurrent()), let chat, chat.activeRun == run,
                      let projects, let quit, !quit.isQuitting,
                      !chat.workspace.isClosed, projectServices.recoveryState == .idle,
                      let selection = projects.selection else { return false }
                return Self.matches(selection, grant: grant) && chat.workspace.selectedChatProject?.key == reference.key
            }
            guard mayContinue() else { throw NativePhoneRunAdmissionError(.projectUnavailable) }

            let handle = try await workspace.startLinkedPhoneRun(request, isCurrent: mayContinue, decideLocally: {
                [weak host] threadID, approvalID, allow in
                if detached { return macOwnerIsCurrent?() == true }
                return host?.authorizeLocalApproval(threadID: threadID, approvalID: approvalID, allow: allow) == true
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
            var result = NativePhoneRunHandle(threadID: handle.threadID, events: handle.events, decide: { id, allow in
                    if !detached { handle.decide(id, allow) }
                }, stop: {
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
            if macOwnerIsCurrent != nil { result.detachFromMac = { detached = true } }
            return result
        } catch {
            finish()
            if retained == nil { chat.retire() }
            throw error
        }
    }

    private func startProjectlessPhoneRun(_ request: NativePhoneRunRequest, profileID: LocalProfileID,
            projectServices: NativeProjectServices, library: NativeChatLibraryService, quit: NativeQuitCoordinator,
            agentStop: NativeAgentRunStopCoordinator,
            makeWorkspace: @MainActor (NativeChatLibraryService, NativeProjectServices) -> WorkspaceStore,
            macOwnerIsCurrent: (@MainActor () -> Bool)?,
            isCurrent: @escaping @MainActor () -> Bool) async throws -> NativePhoneRunHandle {
        guard request.mode == .askForApproval else { throw NativePhoneRunAdmissionError(.approvalModeForbidden) }
        let knownThread: (id: UUID, revision: UInt64)?
        if let threadID = request.threadID {
            guard let heads = await library.linkedLibraryHeads(),
                  let head = heads.first(where: { $0.id == threadID && $0.ownerID == profileID }),
                  !head.archived, head.project == nil, head.madeElsewhere == false,
                  library.thread(id: threadID)?.revision == head.revision else {
                throw NativePhoneRunAdmissionError(.chatUnavailable)
            }
            guard phoneWorkspaces[threadID] == nil, !library.hasRunningResponse(threadID: threadID) else {
                throw NativePhoneRunAdmissionError(.runBusy)
            }
            knownThread = (threadID, head.revision)
        } else {
            guard request.createsProjectlessChat else { throw NativePhoneRunAdmissionError(.chatUnavailable) }
            knownThread = nil
        }
        guard isCurrent(), !quit.isQuitting, !agentStop.isStopping else { throw NativePhoneRunAdmissionError(.deviceOff) }
        let workspace = makeWorkspace(library, projectServices)
        guard let projects = workspace.projects, projects.selection == nil else {
            _ = workspace.finishNativeClose()
            throw NativePhoneRunAdmissionError(.chatUnavailable)
        }
        let thread: (id: UUID, revision: UInt64)
        do {
            if let knownThread { thread = knownThread }
            else {
                let created = try await workspace.createLinkedProjectlessChat()
                thread = (created.id, created.revision)
            }
        } catch {
            _ = workspace.finishNativeClose()
            throw error
        }
        let threadID = thread.id
        let chat = retainPhoneWorkspace(workspace, windowID: projects.windowID, request: request, library: library,
                                        quit: quit, agentStop: agentStop)
        phoneWorkspaces[threadID] = chat
        var detached = false
        let current: @MainActor () -> Bool = { [weak self, weak chat, weak quit, weak agentStop] in
            guard let self, let chat, self.phoneWorkspaces[threadID] === chat,
                  quit?.isQuitting == false, agentStop?.isStopping == false,
                  (detached ? macOwnerIsCurrent?() == true : isCurrent()) else { return false }
            return library.state == .ready && !library.archivedChatIDs.contains(threadID)
                && !library.isDeletingThread(threadID) && library.thread(id: threadID).map { $0.project == nil } == true
        }
        var started = false
        let finish: @MainActor () -> Void = { [weak self, weak chat] in
            guard let self, let chat, self.phoneWorkspaces[threadID] === chat else { return }
            self.retirePhoneChat(threadID)
            if knownThread == nil, !started {
                Task { try? await library.cleanupAbandonedEmptyChat(threadID: threadID) }
            }
        }
        do {
            let handle = try await workspace.prepareProjectlessPhoneRun(request, threadID: threadID,
                revision: thread.revision, isCurrent: current, onFinish: finish)
            var result = NativePhoneRunHandle(threadID: threadID, events: handle.events, decide: handle.decide, stop: handle.stop,
                begin: {
                    do {
                        try handle.begin()
                        started = true
                    } catch { finish(); throw error }
                }, modelName: handle.modelName)
            if macOwnerIsCurrent != nil { result.detachFromMac = { detached = true } }
            return result
        } catch {
            finish()
            throw error
        }
    }

    private func retainPhoneWorkspace(_ workspace: WorkspaceStore, windowID: UUID, request: NativePhoneRunRequest,
                                      library: NativeChatLibraryService, quit: NativeQuitCoordinator,
                                      agentStop: NativeAgentRunStopCoordinator) -> PhoneChatWorkspace {
        let countsTowardProjectLimit = request.projectID != nil
        if countsTowardProjectLimit { phoneWorkspaceCount += 1 }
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
            if countsTowardProjectLimit { self?.phoneWorkspaceCount -= 1 }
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

    struct SavedFolderShares {
        let confirmedIDs: Set<String>
        let hasUnresolvedSavedIDs: Bool
        fileprivate let forgottenIDs: Set<String>
        fileprivate let snapshot: NativeDeviceLinkHost.ProjectSharingSnapshot

        var isShared: Bool { !confirmedIDs.isEmpty }
    }

    struct ProjectSharingMenuState: Equatable {
        enum Action: Equatable { case share, unshare }
        enum Explanation: Equatable {
            case checking, unavailable, unresolvedShares, ambiguousAccess, needsRememberedAccess, shareLimit
        }

        let isChecked: Bool?
        let action: Action?
        let explanation: Explanation?

        static let checking = Self(isChecked: nil, action: nil, explanation: .checking)
        static let unavailable = Self(isChecked: nil, action: nil, explanation: .unavailable)
    }

    struct ProjectSharingMenuLookup {
        fileprivate let snapshot: NativeDeviceLinkHost.ProjectSharingSnapshot
        fileprivate let keysByGrantID: [String: String]
        fileprivate let eligibleIDs: Set<String>
        fileprivate let unresolvedEligibleIDs: Set<String>
        /// Saved shares of folders that are no longer remembered. They share nothing, and a folder
        /// that is remembered again gets a new ID. The next change removes them.
        fileprivate let forgottenIDs: Set<String>

        fileprivate var hasUnresolvedSavedIDs: Bool {
            !snapshot.savedIDs.subtracting(forgottenIDs).isSubset(of: Set(keysByGrantID.keys))
        }

        fileprivate func grantIDs(for projectKey: String) -> Set<String> {
            Set(keysByGrantID.filter { $0.value == projectKey }.keys)
        }

        func state(for projectKey: String) -> ProjectSharingMenuState {
            let matches = grantIDs(for: projectKey)
            if !snapshot.savedIDs.isDisjoint(with: matches) {
                return .init(isChecked: true, action: .unshare,
                             explanation: hasUnresolvedSavedIDs ? .unresolvedShares : nil)
            }
            if hasUnresolvedSavedIDs {
                return .init(isChecked: nil, action: nil, explanation: .unresolvedShares)
            }
            if matches.count > 1 || !unresolvedEligibleIDs.isEmpty {
                return .init(isChecked: false, action: nil, explanation: .ambiguousAccess)
            }
            guard let id = matches.first, eligibleIDs.contains(id) else {
                return .init(isChecked: false, action: nil, explanation: .needsRememberedAccess)
            }
            guard snapshot.canAddProject || !forgottenIDs.isEmpty else {
                return .init(isChecked: false, action: nil, explanation: .shareLimit)
            }
            return .init(isChecked: false, action: .share, explanation: nil)
        }

        func grantIDToShare(for projectKey: String) -> String? {
            guard state(for: projectKey).action == .share else { return nil }
            return grantIDs(for: projectKey).first
        }
    }

    func projectSharingMenuLookup(profileID: LocalProfileID, projectServices: NativeProjectServices,
                                  host: NativeDeviceLinkHost, isCurrent: @MainActor () -> Bool) async throws
        -> ProjectSharingMenuLookup {
        try await resolveProjectSharingGrants(profileID: profileID, projectServices: projectServices,
                                              host: host, savedOnly: false, isCurrent: isCurrent)
    }

    func enableSidebarProjectShare(for project: NativeChatProjectReference, grantID: String, profileID: LocalProfileID,
                                   projectServices: NativeProjectServices, host: NativeDeviceLinkHost,
                                   isCurrent: @MainActor () -> Bool) async throws {
        let lookup = try await projectSharingMenuLookup(profileID: profileID, projectServices: projectServices,
                                                        host: host, isCurrent: isCurrent)
        try Task.checkCancellation()
        guard isCurrent(), projectServices.recoveryState == .idle,
              host.projectSharingSnapshot() == lookup.snapshot,
              lookup.grantIDToShare(for: project.key) == grantID,
              host.availableProjects.contains(where: { $0.id == grantID && !$0.isAllowed }) else {
            throw NativePhoneRunAdmissionError(.projectUnavailable)
        }
        if !lookup.forgottenIDs.isEmpty {
            try host.revokeSavedProjectShares(lookup.forgottenIDs, matching: lookup.snapshot)
        }
        host.setProjectAllowed(grantID, allowed: true)
        guard host.projectSharingSnapshot()?.savedIDs.contains(grantID) == true else {
            throw NativePhoneRunAdmissionError(.projectUnavailable)
        }
    }

    func savedFolderShares(for project: NativeChatProjectReference, profileID: LocalProfileID,
                           projectServices: NativeProjectServices, host: NativeDeviceLinkHost,
                           isCurrent: @MainActor () -> Bool) async throws -> SavedFolderShares {
        let lookup = try await resolveProjectSharingGrants(profileID: profileID, projectServices: projectServices,
                                                           host: host, savedOnly: true, isCurrent: isCurrent)
        return .init(confirmedIDs: lookup.grantIDs(for: project.key), hasUnresolvedSavedIDs: lookup.hasUnresolvedSavedIDs,
                     forgottenIDs: lookup.forgottenIDs, snapshot: lookup.snapshot)
    }

    private func resolveProjectSharingGrants(profileID: LocalProfileID, projectServices: NativeProjectServices,
                                             host: NativeDeviceLinkHost, savedOnly: Bool,
                                             isCurrent: @MainActor () -> Bool) async throws -> ProjectSharingMenuLookup {
        try Task.checkCancellation()
        guard isCurrent(), let snapshot = host.projectSharingSnapshot(), snapshot.profileID == profileID else {
            throw NativePhoneRunAdmissionError(.projectUnavailable)
        }

        func checkContext() throws {
            try Task.checkCancellation()
            guard isCurrent(), projectServices.recoveryState == .idle,
                  host.projectSharingSnapshot() == snapshot else {
                throw NativePhoneRunAdmissionError(.projectUnavailable)
            }
        }

        func sharingGrants() async throws -> (grants: [ProjectGrantRecord], forgottenIDs: Set<String>) {
            let remembered = try await Self.rememberedPhoneGrants(projectServices: projectServices)
            return (remembered
                .filter { $0.ownerID == profileID && (!savedOnly || snapshot.savedIDs.contains(Self.phoneGrantID($0))) }
                .sorted { Self.phoneGrantID($0) < Self.phoneGrantID($1) },
                snapshot.savedIDs.subtracting(remembered.map(Self.phoneGrantID)))
        }

        let (grants, forgottenIDs) = try await sharingGrants()
        try checkContext()
        guard Set(grants.map(Self.phoneGrantID)).count == grants.count else {
            throw NativePhoneRunAdmissionError(.projectUnavailable)
        }
        var keysByGrantID: [String: String] = [:]
        for grant in grants {
            let reference = try? await resolvePhoneProjectReference(grant)
            try checkContext()
            keysByGrantID[Self.phoneGrantID(grant)] = reference?.key
        }
        let currentGrants = try await sharingGrants()
        try checkContext()
        guard grants == currentGrants.grants, forgottenIDs == currentGrants.forgottenIDs else { throw NativePhoneRunAdmissionError(.projectUnavailable) }

        let eligible = Set(grants.filter(Self.isEligiblePhoneGrant).map(Self.phoneGrantID))
        return .init(snapshot: snapshot, keysByGrantID: keysByGrantID,
                     eligibleIDs: eligible.intersection(host.availableProjects.map(\.id)),
                     unresolvedEligibleIDs: eligible.subtracting(keysByGrantID.keys), forgottenIDs: forgottenIDs)
    }

    @discardableResult
    func revokeFolderShares(for project: NativeChatProjectReference, profileID: LocalProfileID,
                            projectServices: NativeProjectServices, host: NativeDeviceLinkHost,
                            isCurrent: @MainActor () -> Bool) async throws
        -> (removedIDs: Set<String>, hasUnresolvedSavedIDs: Bool) {
        let shares = try await savedFolderShares(for: project, profileID: profileID, projectServices: projectServices,
                                                 host: host, isCurrent: isCurrent)
        try Task.checkCancellation()
        guard isCurrent(), projectServices.recoveryState == .idle else {
            throw NativePhoneRunAdmissionError(.projectUnavailable)
        }
        let removed = try host.revokeSavedProjectShares(shares.confirmedIDs.union(shares.forgottenIDs),
                                                        matching: shares.snapshot)
        return (removed.subtracting(shares.forgottenIDs), shares.hasUnresolvedSavedIDs)
    }

    /// What linked devices may be told about, before the host applies sharing. Nil when something cannot be read.
    func linkedLibrarySources(profileID: LocalProfileID, projectServices: NativeProjectServices,
                              library: NativeChatLibraryService, sharedProjectIDs: Set<String>) async
        -> NativeLinkedLibraryCatalog.Sources? {
        guard library.ownerID == profileID, let heads = await library.linkedLibraryHeads(),
              let grants = try? await Self.phoneGrants(profileID: profileID, projectServices: projectServices) else { return nil }
        let lastUse = Dictionary(heads.compactMap { head in head.project.map { ($0.key, head.updatedAtMilliseconds) } },
                                 uniquingKeysWith: max)
        var projects: [NativeLinkedLibraryCatalog.ProjectSource] = []
        for grant in grants where sharedProjectIDs.contains(Self.phoneGrantID(grant)) {
            // A folder that cannot be found now has no usable chats either.
            guard let reference = try? await resolvePhoneProjectReference(grant) else { continue }
            projects.append(.init(grant: grant, reference: reference, lastUsedAtMilliseconds: lastUse[reference.key]))
        }
        guard projectServices.recoveryState == .idle, library.isReady else { return nil }
        return .init(profile: profileID, projects: projects, chatHeads: heads, activityByThreadID: linkedLibraryActivity(library))
    }

    func linkedLibraryActivity(_ library: NativeChatLibraryService) -> [UUID: NativeLinkedLibraryCatalog.Activity] {
        var activity = Dictionary(uniqueKeysWithValues: library.respondingThreadIDs.map {
            ($0, NativeLinkedLibraryCatalog.Activity.running)
        })
        for workspace in library.openWorkspaces + phoneWorkspaces.values.map(\.workspace) {
            for thread in workspace.chatAccess.chatsAwaitingReview { activity[thread] = .needsApproval }
        }
        return activity
    }

    static func phoneProjects(profileID: LocalProfileID, projectServices: NativeProjectServices) async throws
        -> [NativeDeviceLinkHost.ProjectChoice] {
        try await ownedPhoneGrants(profileID: profileID, projectServices: projectServices).map { grant in
            .init(id: phoneGrantID(grant), name: phoneProjectName(grant.displayName) ?? "Unnamed folder",
                  isAllowed: false, isEligible: isEligiblePhoneGrant(grant))
        }
    }

    private static func phoneGrants(profileID: LocalProfileID, projectServices: NativeProjectServices) async throws
        -> [ProjectGrantRecord] {
        try await ownedPhoneGrants(profileID: profileID, projectServices: projectServices).filter(isEligiblePhoneGrant)
    }

    nonisolated private static func isEligiblePhoneGrant(_ grant: ProjectGrantRecord) -> Bool {
        grant.mode == .readWrite && grant.allowsAgentReading && phoneProjectName(grant.displayName) != nil
    }

    private static func ownedPhoneGrants(profileID: LocalProfileID, projectServices: NativeProjectServices) async throws
        -> [ProjectGrantRecord] {
        try await rememberedPhoneGrants(projectServices: projectServices).filter { $0.ownerID == profileID }
    }

    private static func rememberedPhoneGrants(projectServices: NativeProjectServices) async throws
        -> [ProjectGrantRecord] {
        guard projectServices.recoveryState == .idle else { throw NativePhoneRunAdmissionError(.projectUnavailable) }
        let grants = try await projectServices.access.rememberedGrants()
        guard projectServices.recoveryState == .idle else { throw NativePhoneRunAdmissionError(.projectUnavailable) }
        return grants
    }

    nonisolated private static func phoneGrantID(_ grant: ProjectGrantRecord) -> String {
        grant.id.rawValue.uuidString.lowercased()
    }

    nonisolated private static func phoneProjectName(_ label: String) -> String? {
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
