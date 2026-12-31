import AppKit
import FusionCore
import SwiftUI

struct WorkspaceRootView: View {
    @State private var workspace: WorkspaceStore
    @Environment(\.openWindow) private var openWindow
    @Environment(\.fusionReduceMotion) private var reduceMotion
    @Environment(NativeProjectServices.self) private var projectServices
    @Environment(NativeChatLibraryService.self) private var chatServices
    @Environment(NativeModelConnectionStore.self) private var modelConnections
    @Environment(NativeChatModelSelectionStore.self) private var chatModels
    @Environment(NativeCodexSubscriptionStore.self) private var codex
    @Environment(NativeClaudeSubscriptionStore.self) private var claude
    @Environment(\.chatGPTConnections) private var chatGPTConnections
    @Environment(NativeDeviceServices.self) private var deviceServices
    @Environment(NativeQuitCoordinator.self) private var quitCoordinator
    @Environment(NativeUpdateController.self) private var updates: NativeUpdateController?
    @State private var installedUpdateNotice: String?
    @Environment(\.agentRunStopCoordinator) private var agentRunStop
    @Environment(NativeSettingsWorkspaceRouter.self) private var settingsRouter: NativeSettingsWorkspaceRouter?
    @Environment(NativeDeviceLinkHost.self) private var linkedPhones: NativeDeviceLinkHost?
    @Environment(NativeRavenController.self) private var ravenController: NativeRavenController?
    @Environment(NativeAccountRavenController.self) private var accountRavenController: NativeAccountRavenController?
    @Environment(NativeConnectionStore.self) private var ravenConnection: NativeConnectionStore?
#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
    @Environment(\.macLinks) private var macLinks: NativeMacLinkedDevices?
    @State private var macDestination: NativeMacWorkspaceDestination?
#endif
    private struct QuitRegistration {
        let windowID: UUID
        let id: UUID
    }
    @State private var quitRegistration: QuitRegistration?
    @State private var stopRegistration: QuitRegistration?
    @State private var sidebarVisibility: NavigationSplitViewVisibility = .all
    @State private var sidebarContentVisible = true
    @State private var sidebarMotionDisabled = false
    @State private var sidebarRequestedVisibility: NavigationSplitViewVisibility = .all
    @State private var sidebarPresentationTask: Task<Void, Never>?
    /// The last state set here. Only a change by the split view itself becomes a new request.
    @State private var presentedSidebarVisibility: NavigationSplitViewVisibility = .all
    @State private var sidebarVisibilityBeforeFocus: NavigationSplitViewVisibility?
    @SceneStorage("nativeWorkspaceFocusField") private var savedFocusField = false
    @State private var contentTopInset: CGFloat = 0
    @State private var memoryVaults = NativeMemoryGalaxyBookmarks.shared
    @State private var memoryEditor = NativeMemoryVaultEditorState()
    @State private var pendingMemoryDestination: NavigationDestination?
    @State private var showingMemoryLeaveConfirmation = false
    @State private var chatStorageIsLow = false
    @State private var workspaceErrorShakeCount = 0
    @State private var savedDraftDiscardConfirmation: WorkspaceSavedDraftDiscardConfirmation?
    @AppStorage("fusion.homeBrief.enabled") private var homeBriefEnabled = false
#if DEBUG && !FUSION_RELEASE_BUILD
    @AppStorage(NativeHomeBriefDeveloper.enabledKey) private var homeBriefPreviewEnabled = false
    @AppStorage(NativeHomeBriefDeveloper.scenarioKey) private var homeBriefScenario = HomeBriefScenario.firstStart
#endif
    @State private var homeBrief: NativeHomeBrief?
    @State private var homeBriefPresented = false
    @State private var showsHiddenRavenLink = false
    @State private var homeRavenScrollAnchor = NativeHomeRavenScrollAnchor()

    init(workspace: WorkspaceStore? = nil, memoryVaults: NativeMemoryGalaxyBookmarks? = nil) {
        _workspace = State(initialValue: workspace ?? WorkspaceStore(agentApprovalSettings: .shared, chatApprovalPreferences: .shared))
        _memoryVaults = State(initialValue: memoryVaults ?? .shared)
    }

    private var codePaneIDs: [UUID] { workspace.layout.panes.filter { $0.kind == .code }.map(\.id) }
    private var localWorkerPaneIDs: [UUID] { workspace.layout.panes.filter { $0.kind == .localWorker }.map(\.id) }
    private var presentedError: String? {
        if let quitError = quitCoordinator.errorMessage { return quitError }
        if projectServices.localProjectAdmissionSuspended { return workspace.errorMessage }
        return projectServices.cleanupWarning ?? workspace.projects?.errorMessage
            ?? (showsMacDestination ? nil : workspace.errorMessage)
    }

    private func presentSidebar(_ visibility: NavigationSplitViewVisibility) {
        sidebarPresentationTask?.cancel()
        sidebarPresentationTask = nil
        let isVisible = visibility != .detailOnly
        presentedSidebarVisibility = visibility
        guard sidebarVisibility != visibility || sidebarContentVisible != isVisible else { return }
        let animation = FusionMotion.animation(entering: isVisible, reduceMotion: sidebarMotionDisabled)
        guard animation != nil else {
            sidebarVisibility = visibility
            sidebarContentVisible = isVisible
            return
        }

        // Only fade the sidebar content. The split commits its existing layout
        // before the entrance and after the exit.
        if isVisible {
            sidebarVisibility = visibility
        } else {
            withAnimation(animation) { sidebarContentVisible = false }
        }
        sidebarPresentationTask = Task { @MainActor in
            // Give a newly inserted sidebar one layout pass before revealing it.
            let delay: Duration = isVisible ? .milliseconds(17) : .seconds(FusionMotion.exitDuration)
            do { try await Task.sleep(for: delay) } catch { return }
            // The wait can be over before a newer request cancels this one.
            guard !Task.isCancelled else { return }
            if isVisible {
                withAnimation(animation) { sidebarContentVisible = true }
            } else {
                sidebarVisibility = visibility
            }
            sidebarPresentationTask = nil
        }
    }

    var body: some View {
        observeDailyBrief(in: workspaceContent)
#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
            .onChange(of: macLinks?.generation) { _, _ in macDestination = nil }
            .onChange(of: macLinks?.client == nil) { _, missing in
                if missing { macDestination = nil }
            }
#if DEBUG && !FUSION_RELEASE_BUILD
            .onChange(of: macLinks?.fixturePresentation) { _, presentation in
                guard let presentation else { return }
                switch presentation.destination {
                case .thread(let id):
                    guard macLinks?.client != nil else { return }
                    closeRavenOverlay()
                    macDestination = .chat(id)
                case .newChat(let projectID):
                    guard macLinks?.client != nil else { return }
                    closeRavenOverlay()
                    macDestination = .newChat(projectID)
                case .settings:
                    settingsRouter?.requestSettingsTab(.account)
                    openWindow(id: FusionSettingsView.windowID)
                }
            }
#endif
#endif
    }

    private var sidebar: SidebarView {
        var view = SidebarView(workspace: workspace,
            memoryVaultName: deviceServices.profileID.flatMap { memoryVaults.name($0) },
            ravenDestination: ravenDestination, showsDailyBrief: showsHomeBrief,
            openDailyBrief: canOpenHomeBrief ? openHomeBrief : nil,
            closeDailyBrief: closeRavenOverlay)
#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
        view.macDestination = $macDestination
#endif
        return view
    }

    private var workspaceWindow: some View {
        let reviewWorkspace = !workspace.hasScheduledAgentReview
            ? settingsRouter?.phoneReviewWorkspace(in: workspace) ?? workspace : workspace
        let reviewAccess = reviewWorkspace.agentAccess
        let reviewID = reviewAccess.pendingReview?.id
            ?? reviewAccess.pendingCommandReview?.id
            ?? reviewAccess.pendingExternalActionReview?.id
        return NavigationSplitView(columnVisibility: $sidebarVisibility) {
            sidebar
                .opacity(sidebarContentVisible ? 1 : 0)
                .allowsHitTesting(sidebarContentVisible)
                .accessibilityHidden(!sidebarContentVisible)
                .toolbar(removing: .sidebarToggle)
                .navigationSplitViewColumnWidth(min: Spectrum.Metric.sidebarMinimum + Spectrum.Metric.iconRailWidth,
                                                ideal: Spectrum.Metric.sidebarWidth + Spectrum.Metric.iconRailWidth,
                                                max: Spectrum.Metric.sidebarMaximum + Spectrum.Metric.iconRailWidth)
        } detail: {
            WorkspaceDestinationStack {
                FusionMotionPresence(isPresented: installedUpdateNotice != nil, style: .toast) {
                    if let installedUpdateNotice {
                        HStack {
                            Label {
                                Text(verbatim: installedUpdateNotice)
                            } icon: {
                                Image(systemName: "checkmark.circle")
                            }
                            .accessibilityIdentifier("fusion.update.installed")
                            Spacer()
                            Button("Dismiss update notice", systemImage: "xmark") { self.installedUpdateNotice = nil }
                                .labelStyle(.iconOnly)
                                .frame(width: 24, height: 24)
                                .accessibilityLabel("Dismiss")
                        }
                        .font(.callout)
                        .padding(10)
                    }
                }
                FusionMotionPresence(isPresented: updates?.updateProblem != nil, style: .toast) {
                    if let updates, let problem = updates.updateProblem {
                        HStack(alignment: .top) {
                            NativeUpdateProblemLabel(problem: problem)
                            Spacer()
                            Button("Dismiss update notice", systemImage: "xmark") { updates.dismissUpdateProblem() }
                                .labelStyle(.iconOnly)
                                .frame(width: 24, height: 24)
                        }
                        .padding(10)
                    }
                }
                presentationNoticeBanner
                if let linkedPhones, settingsRouter?.activeWorkspaceID == ObjectIdentifier(workspace) {
                    NativeLinkedLibraryNote(host: linkedPhones)
                }
                if let notice = linkedPhones?.runAdmissionNotice,
                   settingsRouter?.activeWorkspaceID == ObjectIdentifier(workspace) {
                    NativeDismissibleNoticeStrip(identity: "linked-phone-admission:\(notice)") {
                        Text(notice).font(.callout).foregroundStyle(Spectrum.warning).padding(10)
                    }
                }
                if let pendingThread = settingsRouter?.pendingPhoneReview(in: workspace) {
                    NativeDismissibleNoticeStrip(identity: "linked-phone-review:\(pendingThread.uuidString)") {
                        HStack {
                            Label("A linked phone is waiting for approval.", systemImage: "hand.raised")
                            Spacer()
                            Button("Open chat") { workspace.selectChat(threadID: pendingThread) }
                        }
                        .font(.callout)
                        .padding(10)
                    }
                }
                FusionMotionPresence(isPresented: chatStorageIsLow && workspace.destination == .chat, style: .toast) {
                    if chatStorageIsLow, workspace.destination == .chat {
                        NativeDismissibleNoticeStrip(identity: "chatLowDiskSpace") {
                        Label("Disk space is low. Free up space to keep saving chats.", systemImage: "externaldrive.badge.exclamationmark")
                            .font(.callout).foregroundStyle(Spectrum.warning)
                            .padding(10)
                            .accessibilityIdentifier("fusion.chat.storage.lowDiskSpace")
                        }
                    }
                }
                FusionMotionPresence(isPresented: workspace.savedDraftWindowOffer != nil, style: .toast) {
                    if let offer = workspace.savedDraftWindowOffer {
                        HStack {
                            Button("Open Saved Draft Window") {
                                guard workspace.savedDraftWindowOffer == offer else { return }
                                openWindow(id: "workspace", value: offer.sceneID)
                            }
                                .accessibilityIdentifier("workspace.savedDraft.open")
                            Spacer()
                            Button("Discard draft…") {
                                savedDraftDiscardConfirmation = workspace.makeSavedDraftDiscardConfirmation(offer)
                            }
                            .disabled(!workspace.canDiscardSavedDraftWindow)
                            .accessibilityIdentifier("workspace.savedDraft.discard")
                            Button("Dismiss saved draft notice", systemImage: "xmark") { workspace.dismissSavedDraftWindow(offer) }
                                .labelStyle(.iconOnly)
                                .frame(width: 24, height: 24)
                                .accessibilityLabel("Dismiss")
                                .accessibilityIdentifier("workspace.savedDraft.dismiss")
                        }
                        .font(.callout)
                        .padding(10)
                        .disabled(quitCoordinator.isQuitting || workspace.isDiscardingSavedDraft)
                    }
                }
                if workspace.hasKeptEditorDrafts {
                    HStack {
                        NativeDismissibleNoticeStrip(identity: "keptEditorDrafts") {
                        Text("Fusion kept unsaved editor drafts from the last session.")
                        }
                        Spacer()
                        Button("Open Kept Drafts") { workspace.openKeptEditorDrafts() }
                            .help("Fusion kept unsaved editor drafts from the last session. Open the kept drafts.")
                            .accessibilityHint("Fusion kept unsaved editor drafts from the last session.")
                    }
                    .font(.callout)
                    .padding(10)
                    .disabled(quitCoordinator.isQuitting)
                }
                ProjectSourceSaveReviewBanner(workspace: workspace)
                ProjectProfileRecoveryBanner(services: projectServices, workspace: workspace)
                    .disabled(quitCoordinator.isQuitting)
                workspaceErrorBanner
                chatDeletionBanner

            } content: {
                workspaceDetail
            }
            .task(id: deviceServices.profileID) {
                if let profileID = deviceServices.profileID { memoryVaults.load(profileID) }
            }
            .background(Spectrum.canvas, ignoresSafeAreaEdges: [])
            .foregroundStyle(Spectrum.text)
        }
        .task {
            if let notice = updates?.takeInstalledUpdateNotice() { installedUpdateNotice = notice }
        }
        .task(id: installedUpdateNotice) {
            guard let notice = installedUpdateNotice else { return }
            do { try await Task.sleep(for: .seconds(8)) }
            catch { return }
            if installedUpdateNotice == notice { installedUpdateNotice = nil }
        }
        .onAppear {
            sidebarMotionDisabled = reduceMotion
            workspace.applyFocusFieldVisibility = { [visibility = $sidebarRequestedVisibility,
                beforeFocus = $sidebarVisibilityBeforeFocus, saved = $savedFocusField] active in
                if active {
                    beforeFocus.wrappedValue = visibility.wrappedValue
                    visibility.wrappedValue = .detailOnly
                } else if let previous = beforeFocus.wrappedValue {
                    beforeFocus.wrappedValue = nil
                    visibility.wrappedValue = previous
                }
                saved.wrappedValue = active
            }
            workspace.setFocusFieldActive(savedFocusField)
        }
        .onDisappear {
            workspace.applyFocusFieldVisibility = nil
            sidebarPresentationTask?.cancel()
            sidebarPresentationTask = nil
            presentedSidebarVisibility = sidebarRequestedVisibility
            sidebarVisibility = sidebarRequestedVisibility
            sidebarContentVisible = sidebarVisibility != .detailOnly
        }
        .onChange(of: reduceMotion) { _, disabled in
            sidebarMotionDisabled = disabled
            if disabled { presentSidebar(sidebarRequestedVisibility) }
        }
        .onChange(of: savedFocusField) { _, active in workspace.setFocusFieldActive(active) }
        .onChange(of: workspace.pendingChatRename?.id) { _, renameID in
            if renameID != nil { sidebarRequestedVisibility = .all }
        }
        .onChange(of: sidebarVisibility) { _, visibility in
            guard sidebarPresentationTask == nil, presentedSidebarVisibility != visibility,
                  sidebarRequestedVisibility != visibility else { return }
            sidebarRequestedVisibility = visibility
        }
        .onChange(of: sidebarRequestedVisibility) { _, visibility in
            presentSidebar(visibility)
            if visibility == .detailOnly, let rename = workspace.pendingChatRename {
                workspace.cancelChatRename(rename.id)
            }
            guard workspace.isFocusFieldActive, sidebarVisibilityBeforeFocus != nil,
                  visibility != .detailOnly else { return }
            sidebarVisibilityBeforeFocus = nil
            workspace.setFocusFieldActive(false)
        }
        .background(Spectrum.rail, ignoresSafeAreaEdges: [])
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
            deviceServices.chats?.modelUsage?.refreshCalendar()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            deviceServices.chats?.modelUsage?.refreshCalendar()
            if let updates, !updates.isRestartPending { updates.recheckStagedInstallation() }
        }
        .environment(\.memoryCitationOwner, deviceServices.profileID)
        .environment(\.openMemoryCitation, { request in
            guard let profile = deviceServices.profileID, !memoryEditor.hasDraft,
                  request.receipt.permits(request.path, vaultID: memoryVaults.record(profile)?.id) else { return }
            workspace.select(.memory)
            if workspace.destination == .memory { memoryEditor.citationRequest = request }
        })
        .overlay {
            if workspace.quickOpen.isPresented {
                QuickOpenPaletteView(store: workspace.quickOpen, workspace: workspace)
            }
        }
        .clipped()
        .padding(.top, contentTopInset)
        .navigationTitle(workspaceContextTitle)
        .modifier(WorkspaceWindowTitleVisibility())
        .toolbar { workspaceToolbar }
        .toolbarBackground(Spectrum.rail, for: .windowToolbar)
        .modifier(VisibleFullScreenToolbar())
        .sheet(isPresented: Binding(get: {
            (reviewAccess.pendingReview != nil &&
                !(reviewWorkspace === workspace && workspace.hasReachableInlineMutationReview(
                    for: reviewAccess, mainCanvasCovered: showsHomeBrief || showsHiddenRavenLink))) ||
                reviewAccess.pendingCommandReview != nil
                || reviewAccess.pendingExternalActionReview != nil || workspace.browserTransferReviews.pending != nil
        }, set: { shown in
            if !shown {
                if let reviewID { reviewAccess.resolveReview(id: reviewID, approved: false) }
                workspace.browserTransferReviews.cancel()
            }
        })) {
            if let review = reviewAccess.pendingReview {
                NativeAgentMutationReviewView(review: review, decide: { approved in
                    reviewAccess.resolveReview(id: review.id, approved: approved)
                }, stop: { reviewWorkspace.stopAgentReview(id: review.id) },
                   isSavingDecision: reviewAccess.isSavingReviewDecision,
                   hunkPlan: reviewAccess.pendingHunkPlan,
                   onApplyHunks: { reviewAccess.approveHunkReview(id: review.id, hunkIDs: $0) },
                   onRejectHunks: { reviewAccess.resolveHunkReview(id: review.id, hunkIDs: nil) })
                    .id(review.id)
            } else if let review = reviewAccess.pendingCommandReview {
                NativeAgentCommandReviewView(review: review, resolve: { approved in
                    guard reviewAccess.pendingCommandReview?.id == review.id else { return }
                    reviewAccess.resolveReview(id: review.id, approved: approved)
                }, stop: { reviewWorkspace.stopAgentReview(id: review.id) },
                   isSavingDecision: reviewAccess.isSavingReviewDecision)
            } else if let review = reviewAccess.pendingExternalActionReview {
                NativeAgentExternalActionReviewView(review: review, resolve: { approved in
                    reviewAccess.resolveReview(id: review.id, approved: approved)
                }, stop: { reviewWorkspace.stopAgentReview(id: review.id) })
            } else if let request = workspace.browserTransferReviews.pending {
                NativeBrowserTransferReviewView(request: request, resolve: { approved in
                    workspace.browserTransferReviews.resolve(id: request.id, approved: approved)
                }, revokeAccess: {
                    workspace.browserTransferReviews.cancel()
                    workspace.browsers.stopAgentAccess()
                })
                .onChange(of: workspace.isCurrentBrowserTransfer(request), initial: true) { _, current in
                    if !current { workspace.browserTransferReviews.resolve(id: request.id, approved: false) }
                }
                .onDisappear { workspace.browserTransferReviews.resolve(id: request.id, approved: false) }
            }
        }
        .sheet(isPresented: Binding(get: {
            settingsRouter?.isShowingFolderAccess(for: workspace) == true
        }, set: { shown in
            if !shown { settingsRouter?.dismissFolderAccess(for: workspace) }
        })) {
            FolderAccessSheet(workspace: workspace) {
                settingsRouter?.dismissFolderAccess(for: workspace)
            }
        }
        .sheet(isPresented: Binding(get: {
            workspace.isRunLedgerPresented
        }, set: { shown in
            if !shown { workspace.dismissRunLedger() }
        })) {
            NativeAgentRunHistoryView(library: chatServices)
                .frame(minWidth: 800, minHeight: 500)
        }
        .sheet(item: Binding(get: { workspace.deckChatExport }, set: { value in
            if value == nil { workspace.dismissDeckChatExport() }
        })) { request in
            ChatPortabilityView(request: request) { workspace.selectChat(threadID: $0) }
        }
        .frame(minWidth: 760, minHeight: 540)
        .modifier(NativeChatNotificationObserver(workspace: workspace))
        .focusedSceneValue(\.workspaceStore, workspace)
        .focusedSceneValue(\.workspaceSidebarVisibility, $sidebarRequestedVisibility)
        .background {
            if let projects = workspace.projects {
                ProjectPickerPresenter(projects: projects)
                if let preview = projects.filePreview { ProjectFilePreviewPresenter(preview: preview) }
                ProjectProfileRecoveryPresenter(services: projectServices, windowID: projects.windowID)
            }
            if let chatProject = workspace.focusedConcurrentChatProject {
                ProjectPickerPresenter(projects: chatProject)
                    .id(chatProject.windowID)
            }
            WorkspaceLossPresenter(workspace: workspace)
            NativeProjectWindowLifecycle(ownerID: ObjectIdentifier(workspace), onShouldClose: { attachment in
                workspace.requestNativeWindowClose(retry: attachment.retry, attachment: attachment)
            }, onClose: {
                workspace.browserTransferReviews.cancel()
                settingsRouter?.unregister(workspace: workspace)
                _ = workspace.finishNativeClose()
                if let registration = stopRegistration {
                    agentRunStop?.unregister(id: registration.windowID, registrationID: registration.id)
                    stopRegistration = nil
                }
                if let registration = quitRegistration {
                    quitRegistration = nil
                    quitCoordinator.retainClosedWindow(id: registration.windowID, registrationID: registration.id, owner: workspace) {
                        await workspace.finishClosedWindowCleanup()
                    }
                }
            }, onAttachWindow: { window in
                settingsRouter?.register(window: window, workspace: workspace,
                    openWorkspace: { [openWindow] in openWindow(id: "workspace", value: UUID()) })
                workspace.attachSourceSaveWindow(window)
                Self.configureWindowChrome(window)
                WorkspaceSidebarAccessory.install(in: window, visibility: $sidebarRequestedVisibility,
                    contentTopInset: $contentTopInset, minimumTitlebarHeight: Spectrum.Metric.titlebar)
            }, onAttach: { attachment in
                workspace.bindNativeWindowCloseAttachment(attachment)
            }).frame(width: 0, height: 0)
        }
    }

    private var workspaceContent: some View {
        workspaceWindow
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didMiniaturizeNotification)) { notification in
            if let window = notification.object as? NSWindow,
               workspace.browsers.sessions.values.contains(where: { $0.webView.window === window }) {
                workspace.browserTransferReviews.cancel()
                workspace.browsers.stopAgentAccess()
            }
        }
        .task { await configureNativeWorkspace() }
        .onChange(of: workspace.projects?.remembered.map { "\($0.id.rawValue):\($0.revision)" }) { _, _ in
            if let linkedPhones { Task { await linkedPhones.refreshProjects() } }
        }
        .task {
            while !Task.isCancelled {
                let isLow = await deviceServices.chatStorageSpaceIsLow()
                guard !Task.isCancelled else { return }
                chatStorageIsLow = isLow
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
            }
        }
        .onChange(of: modelConnections.isLoaded, initial: true) { _, loaded in
            // Loading is shared across windows. A surviving window must finish
            // selection setup even if the window that began the read closed.
            guard loaded, !workspace.isClosed else { return }
            chatModels.load(local: modelConnections)
            initializeChatChoices()
        }
        .onChange(of: admittedLegacyRegistration, initial: true) { _, id in
            if let id { try? chatModels.promoteManagedCodexChoices(to: id) }
        }
        .onChange(of: chatServices.isReady, initial: true) { _, _ in initializeChatChoices() }
        .onChange(of: codePaneIDs) { _, ids in
            Task {
                guard !workspace.isClosed, !Task.isCancelled else { return }
                await workspace.projects?.syncPanes(ids)
            }
        }
        .onChange(of: localWorkerPaneIDs) { _, ids in
            guard !workspace.isClosed else { return }
            workspace.projects?.syncLocalWorkerPanes(ids)
        }
        .onChange(of: workspace.destination) { old, next in
            guard old == .memory, next != .memory, memoryEditor.hasDraft else { return }
            pendingMemoryDestination = next
            workspace.select(.memory)
            showingMemoryLeaveConfirmation = true
        }
        .alert("Discard saved draft?", isPresented: Binding(
            get: { savedDraftDiscardConfirmation != nil },
            set: { if !$0 { savedDraftDiscardConfirmation = nil } }
        ), presenting: savedDraftDiscardConfirmation) { confirmation in
            Button("Cancel", role: .cancel) { savedDraftDiscardConfirmation = nil }
                .keyboardShortcut(.defaultAction)
            Button("Discard draft", role: .destructive) {
                savedDraftDiscardConfirmation = nil
                Task { await workspace.discardSavedDraftWindow(confirmation) }
            }
            .disabled(quitCoordinator.isQuitting)
        } message: { confirmation in
            let offer = confirmation.offer
            let kinds = [
                offer.composerDraftCount > 0 ? "saved chat drafts" : nil,
                offer.editorDraftCount > 0 ? "kept editor drafts" : nil
            ].compactMap { $0 }.joined(separator: " and ")
            Text("Discard the \(kinds) from this saved window? This cannot be undone.")
        }
        .alert("Discard unsaved Memory Vault changes?", isPresented: $showingMemoryLeaveConfirmation) {
            Button("Keep editing", role: .cancel) { pendingMemoryDestination = nil }
            Button("Discard changes", role: .destructive) {
                let next = pendingMemoryDestination
                pendingMemoryDestination = nil
                memoryEditor.clear()
                if let next { workspace.select(next) }
            }
        } message: { Text("Your Markdown draft will be lost if you leave Memory Vault.") }
    }

    private var admittedLegacyRegistration: UUID? {
        guard chatModels.isLoaded, let id = chatGPTConnections?.legacyMigrationRegistrationID,
              chatGPTConnections?.activeMergedRegistrationID == id else { return nil }
        return id
    }

    static func configureWindowChrome(_ window: NSWindow) {
        window.styleMask.remove(.fullSizeContentView)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.backgroundColor = Spectrum.nativeRail
    }

    @MainActor
    private func configureNativeWorkspace() async {
        guard !workspace.isClosed, !Task.isCancelled else { return }
        workspace.linkedPhoneHost = linkedPhones
        workspace.configureAgentLeases(projectServices: projectServices)
        workspace.bindChatModels(chatModels, local: modelConnections, codex: codex, claude: claude, chatGPT: chatGPTConnections)
        if let id = admittedLegacyRegistration { try? chatModels.promoteManagedCodexChoices(to: id) }
        // Local projects, history and native quit ownership must be ready before
        // a model credential read can wait for macOS authorization.
        workspace.bindChatLibrary(chatServices)
        settingsRouter?.retryPendingNotificationChat(currentOwnerID: deviceServices.profileID)
        if workspace.projects == nil {
            let projects = projectServices.makeWindow()
            projects.reviewedFileCheckpoints = workspace.projectCheckpoints
            workspace.projects = projects
        }
        if quitRegistration == nil, let projects = workspace.projects {
            let registrationID = quitCoordinator.register(id: projects.windowID, owner: workspace,
                refusalReason: { [weak workspace] in workspace?.nativeQuitRefusalReason },
                prepareForUpdate: { [weak workspace] in workspace?.prepareForNativeUpdate() },
                prepare: { [weak workspace] in workspace?.prepareForNativeQuit() })
            quitRegistration = QuitRegistration(windowID: projects.windowID, id: registrationID)
            workspace.setTerminalQuitRegistration(registrationID, windowID: projects.windowID)
        }
        if stopRegistration == nil, let agentRunStop, let projects = workspace.projects {
            let registrationID = agentRunStop.register(id: projects.windowID, owner: workspace,
                isActive: { [weak workspace] in workspace?.hasActiveAgentRuns == true },
                begin: { [weak workspace] in workspace?.beginAgentRunStop() },
                drain: { [weak workspace] in await workspace?.drainAgentRunStop() ?? true },
                end: { [weak workspace] in workspace?.endAgentRunStop() })
            stopRegistration = QuitRegistration(windowID: projects.windowID, id: registrationID)
        }
        await workspace.projects?.syncPanes(codePaneIDs)
        workspace.projects?.syncLocalWorkerPanes(localWorkerPaneIDs)
        guard !workspace.isClosed, !Task.isCancelled else { return }
        await workspace.projects?.loadRecents()
        guard !workspace.isClosed, !Task.isCancelled else { return }
        await modelConnections.load()
    }

    private func initializeChatChoices() {
        guard chatModels.isLoaded, chatServices.isReady else { return }
        do { try chatModels.initializeLibrary(chatServices) }
        catch { workspace.errorMessage = "Chat model choices are unavailable. Review Models settings before sending." }
    }

    private var visibleToolbarPaneIDs: [UUID] {
        let layout = workspace.layout
        return ([layout.focusedPaneID, layout.workPanel.primaryPaneID] + layout.workTabs.map(\.id)).filter { id in
            layout.poppedPanes[id] == nil && workspace.isPaneVisible(id)
        }
    }

    private var ravenIdentity: NativeRavenIdentityPresentation {
        ravenConnection?.ravenIdentity.presentation(for: ravenConnection?.connected?.credentialKey) ?? .standard
    }

    private var hasCachedRaven: Bool {
        ravenConnection?.ravenIdentity.showsCachedIdentity(for: ravenConnection?.connected?.credentialKey) == true
    }

    private var ravenVisibilityEnabled: Bool { ravenController?.ravenVisibilityEnabled == true }

    private var ravenDestination: NativeRavenSidebarDestination? {
        NativeRavenSidebarDestination.visible(paired: ravenController, account: accountRavenController,
                                              connection: ravenConnection)
    }

    private var canOpenHomeBrief: Bool { homeBriefEnabled && ravenDestination != nil }

    private var showsAccountRaven: Bool {
        workspace.isRavenSelected && !workspace.isPairedRavenSelected && ravenDestination == .account
    }

    private var showsSharedRaven: Bool {
        guard showsAccountRaven, let accountRavenController,
              !accountRavenController.showsLegacyChat ||
                (hasCachedRaven && !accountRavenController.shouldShowInSidebar) else { return false }
        return accountRavenController.presentationMatches(ravenConnection?.connected?.credentialKey)
    }

    private func observeDailyBrief<Content: View>(in content: Content) -> some View {
        content
            .onOpenURL(perform: openRavenLink)
            .onChange(of: ravenVisibilityEnabled, initial: true) { _, enabled in
                if enabled {
                    showsHiddenRavenLink = false
                    rebindHomeBrief()
                } else {
                    let wasViewingRaven = workspace.isRavenSelected || homeBriefPresented
                    leaveHomeBrief()
                    if wasViewingRaven { workspace.createChat() }
                }
            }
            .onChange(of: homeBriefEnabled) { _, enabled in
                if !enabled { resetHomeBrief() }
            }
            .onChange(of: ravenConnection?.serverAddress) { previous, address in
                if previous?.isEmpty != false, address?.isEmpty == false,
                   showsHomeBrief, homeBrief?.scenario == .checking {
                    rebindHomeBrief()
                } else {
                    resetHomeBrief()
                }
            }
            .onChange(of: ravenConnection?.connected?.credentialKey.account) { previous, account in
                if previous == nil, account != nil, showsHomeBrief, homeBrief?.usesHostedAuthority == true {
                    checkHomeBriefDiscovery()
                    rebindHomeBrief()
                } else {
                    resetHomeBrief()
                }
            }
            .onChange(of: ravenConnection?.hostedSession?.accountRavenGrantID) { _, _ in
                if showsHomeBrief, homeBrief?.usesHostedAuthority == true { checkHomeBriefDiscovery() }
                rebindHomeBrief()
            }
            .onChange(of: accountRavenController?.agents) { _, _ in
                if canOpenHomeBrief, homeBrief?.usesHostedAuthority == true { homeBrief?.updateManagedNodes(homeBriefNodes) }
            }
            .onChange(of: homeBriefWithoutClientScenario) { _, _ in rebindHomeBrief() }
            .onChange(of: workspace.isRavenSelected) { _, _ in leaveHomeBrief() }
            .onChange(of: workspace.isPairedRavenSelected) { _, _ in leaveHomeBrief() }
            .onChange(of: workspace.destination) { _, _ in leaveHomeBrief() }
            .onChange(of: workspace.focusedChatThreadID) { _, _ in leaveHomeBrief() }
#if DEBUG && !FUSION_RELEASE_BUILD
            .onChange(of: homeBriefPreviewEnabled) { _, _ in resetHomeBrief() }
            .onChange(of: homeBriefScenario) { _, scenario in homeBrief?.selectScenario(scenario) }
#endif
    }

    private var workspaceDetail: some View {
        destinationContent
            .opacity(showsHomeBrief || showsHiddenRavenLink || showsMacDestination ? 0 : 1)
            .allowsHitTesting(!showsHomeBrief && !showsHiddenRavenLink && !showsMacDestination)
            .accessibilityHidden(showsHomeBrief || showsHiddenRavenLink || showsMacDestination)
            .disabled(showsHomeBrief || showsHiddenRavenLink || showsMacDestination)
            .overlay {
                if showsHiddenRavenLink && !ravenVisibilityEnabled {
                    VStack(spacing: Spectrum.Space.md) {
                        Text("Raven is hidden")
                            .font(.title2.weight(.semibold))
                        Button("Open Settings") {
                            settingsRouter?.requestSettingsTab(.general)
                            openWindow(id: FusionSettingsView.windowID)
                        }
                        .buttonStyle(.borderedProminent)
                        Button("Back", action: closeRavenOverlay)
                            .buttonStyle(.borderless)
                            .keyboardShortcut(.cancelAction)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Spectrum.canvas)
                    .accessibilityIdentifier("workspace.raven.hidden")
                } else if showsHomeBrief, let homeBrief {
                    NativeHomeBriefView(model: homeBrief, backTitle: workspace.isRavenSelected ? "Back to Raven" : "Back",
                                        onSignIn: openAccountForHomeBrief, onBack: leaveHomeBrief)
                } else {
                    linkedMacDetail
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if !showsHomeBrief, !showsHiddenRavenLink, let review = foldedBrowserQuestion {
                    BrowserNavigationQuestionView(review: review)
                        .padding(Spectrum.Space.sm)
                        .frame(maxWidth: .infinity)
                        .background(Spectrum.canvas)
                }
            }
    }

    private var foldedBrowserQuestion: NativeBrowserNavigationReview? {
        if !workspace.isPanelSideChatPresented, let review = workspace.sideChat?.pane.browserNavigationReview,
           review.pending != nil { return review }
        for pane in workspace.layout.panes where pane.kind == .chat && !workspace.isPaneVisible(pane.id) {
            if let review = workspace.chatStore(for: pane.id)?.browserNavigationReview, review.pending != nil {
                return review
            }
        }
        return nil
    }

    @ViewBuilder private var linkedMacDetail: some View {
#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
        if let macDestination, let client = macLinks?.client {
            macDetail(client: client, destination: macDestination)
                .id(macLinks?.generation)
        }
#endif
    }

    private var showsMacDestination: Bool {
#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
        macDestination != nil && macLinks?.client != nil
#else
        false
#endif
    }

#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
    @ViewBuilder private func macDetail(client: NativeMacLinkedChatClient,
                                         destination: NativeMacWorkspaceDestination) -> some View {
        switch destination {
        case .chat(let id):
            NativeMacLinkedChatView(client: client, threadID: id, newProjectID: nil,
                onBack: { macDestination = nil })
        case .newChat(let projectID):
            NativeMacLinkedChatView(client: client, threadID: nil, newProjectID: projectID,
                onBack: { macDestination = nil })
        case .newProjectlessChat:
            NativeMacLinkedChatView(client: client, threadID: nil, newProjectID: nil, isNewProjectless: true,
                onBack: { macDestination = nil })
        }
    }
#endif

    private var showsHomeBrief: Bool { canOpenHomeBrief && homeBriefPresented && homeBrief != nil }

    private var homeBriefNodes: [HomeBriefManagedNode] {
        guard homeBriefEnabled, let controller = accountRavenController,
              controller.presentationMatches(ravenConnection?.connected?.credentialKey) else { return [] }
        return controller.agents.compactMap { agent in
            guard agent.status == .online, let id = UUID(uuidString: agent.id) else { return nil }
            return HomeBriefManagedNode(id: id, name: agent.name)
        }
    }

    private var homeBriefWithoutClientScenario: HomeBriefScenario {
        guard let connection = ravenConnection else { return .noServer }
        guard connection.connected != nil else {
            switch connection.phase {
            case .loading, .reconnecting, .refreshing: return .checking
            default: return connection.serverAddress.isEmpty ? .noServer : .signIn
            }
        }
        guard let hosted = connection.hostedSession else {
            return connection.phase == .idle ? .checkFailed : .checking
        }
        if hosted.handshake != nil || hosted.isBlocked { return .unavailable }
        return hosted.hasError ? .checkFailed : .checking
    }

    private func openHomeBrief() {
        guard canOpenHomeBrief, !homeBriefPresented else { return }
#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
        macDestination = nil
#endif
        homeRavenScrollAnchor.capture()
#if DEBUG && !FUSION_RELEASE_BUILD
        if homeBrief == nil, homeBriefPreviewEnabled, let credential = ravenConnection?.connected?.credentialKey {
            homeBrief = .forDeveloper(scenario: homeBriefScenario, issuer: credential.account.issuer.rawValue,
                                      ownerID: credential.account.ownerId)
        }
#endif
        if homeBrief?.usesHostedAuthority != false {
            checkHomeBriefDiscovery()
            // A grant can renew while Show Raven is off. Reopen against the
            // current authority without replacing any same-owner saved display.
            rebindHomeBrief()
        }
        if homeBrief == nil {
            let client = ravenConnection?.hostedSession?.homeBriefClient()
            homeBrief = NativeHomeBrief(client: client, managedNodes: homeBriefNodes,
                                        initialScenario: client == nil ? homeBriefWithoutClientScenario : .checking)
        }
        homeBriefPresented = true
    }

    private func checkHomeBriefDiscovery() {
        guard canOpenHomeBrief else { return }
        if let hosted = ravenConnection?.hostedSession, hosted.handshake == nil {
            hosted.checkConnection(checkEvents: false)
        }
    }

    private func rebindHomeBrief() {
        guard canOpenHomeBrief, let homeBrief, homeBrief.usesHostedAuthority else { return }
        let client = ravenConnection?.hostedSession?.homeBriefClient()
        homeBrief.rebind(client: client, managedNodes: homeBriefNodes, withoutClient: homeBriefWithoutClientScenario)
    }

    private func closeRavenOverlay() {
        showsHiddenRavenLink = false
        leaveHomeBrief()
    }

    private func leaveHomeBrief() {
        guard homeBriefPresented else { return }
        homeBriefPresented = false
        homeBrief?.leaveReader()
        homeRavenScrollAnchor.restore()
    }

    private func openRavenLink(_ url: URL) {
        guard let link = NativeRavenDestinationLink(url: url) else { return }
#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
        macDestination = nil
#endif
        guard ravenVisibilityEnabled else {
            showsHiddenRavenLink = true
            return
        }
        guard let ravenDestination else { return }
        switch link {
        case .raven:
            leaveHomeBrief()
            workspace.selectRaven(paired: ravenDestination == .paired)
        case .home:
            openHomeBrief()
        }
    }

    private func openAccountForHomeBrief() {
        leaveHomeBrief()
        settingsRouter?.requestSettingsTab(.account)
        openWindow(id: FusionSettingsView.windowID)
    }

    private func resetHomeBrief() {
        leaveHomeBrief()
        homeBrief?.invalidate()
        homeBrief = nil
    }

    private var toolbarChatPaneID: UUID? {
        guard !showsSharedRaven else { return nil }
        return visibleToolbarPaneIDs.first { workspace.chatStore(for: $0) != nil }
    }

    private var workspaceContextTitle: String {
        if showsSharedRaven { return ravenIdentity.name }
        return toolbarChatPaneID.flatMap { workspace.chatStore(for: $0)?.selectedThreadID }
            .flatMap { chatServices.thread(id: $0)?.title }
            ?? workspace.projects?.selection?.displayName
            ?? "Workspace"
    }

    private var workspaceFolderName: String {
        if let paneID = toolbarChatPaneID, workspace.chatStore(for: paneID)?.selectedThreadID != nil {
            return workspace.associatedProject(for: paneID)?.displayName ?? "No project"
        }
        return workspace.projects?.selection?.displayName ?? "No project"
    }

    private var workspaceNavigationTitle: some View {
        let title = workspaceContextTitle
        return HStack(spacing: 8) {
            if showsSharedRaven {
                NativeRavenIdentityAvatar(identity: ravenIdentity, size: 15)
            } else {
                Image(systemName: "folder")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .help(workspaceFolderName)
            }
            Text(title)
                .font(.system(size: 13))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: 320, alignment: .leading)
        }
        .accessibilityLabel("Workspace")
        .accessibilityValue(Text(verbatim: title))
        .accessibilityIdentifier("workspace.titlebar.context")
    }

    @ToolbarContentBuilder
    private var workspaceToolbar: some ToolbarContent {
        let paneID = toolbarChatPaneID
        let chat = paneID.flatMap { workspace.chatStore(for: $0) }
        if #available(macOS 26.0, *) {
            ToolbarItem(placement: .navigation) { workspaceNavigationTitle }
                .sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: .navigation) { workspaceNavigationTitle }
        }
        if #available(macOS 26.0, *) {
            ToolbarSpacer(.flexible, placement: .primaryAction)
        }
        ToolbarItemGroup(placement: .primaryAction) {
            WorkspaceChatActions(workspace: workspace, paneID: paneID, chat: chat,
                                 localWorker: deviceServices.localWorker, chatFirst: true) {
                if workspace.isSummaryPanelCollapsed && ConversationSummaryCard.canShowInWorkPanel(workspace: workspace) {
                    Button("Show Conversation Summary", systemImage: "text.alignleft") {
                        workspace.setSummaryPanelCollapsed(false)
                    }
                    .disabled(!canUseToolbarTools)
                }
                Button("Previous Work Tab", systemImage: "chevron.left") { workspace.selectPreviousWorkTab() }
                    .disabled(workspace.layout.workTabs.count < 2 || !canUseToolbarTools)
                Button("Next Work Tab", systemImage: "chevron.right") { workspace.selectNextWorkTab() }
                    .disabled(workspace.layout.workTabs.count < 2 || !canUseToolbarTools)
                if let target = visibleToolbarPaneIDs.first,
                   let pane = workspace.layout.panes.first(where: { $0.id == target }) {
                    Divider()
                    WorkspacePaneHeader.arrangementActions(workspace: workspace, pane: pane)
                    Divider()
                    Button("Close \(workspace.label(for: pane)) Pane", systemImage: "xmark") { workspace.requestClose(pane.id) }
                        .disabled(workspace.layout.panes.count == 1)
                }
            } title: {
                Label("More Workspace Actions", systemImage: "ellipsis").labelStyle(.iconOnly)
            }
            .accessibilityIdentifier("workspace.titlebar.more")
            let toolsActionTitle = toolsAreVisible ? "Hide Tools" : "Show Tools"
            Button("Tools", systemImage: "sidebar.right", action: toggleTools)
                .labelStyle(.iconOnly)
                .disabled(!canUseToolbarTools)
                .accessibilityLabel(Text(verbatim: toolsActionTitle))
                .help(toolsActionTitle)
                .accessibilityIdentifier("workspace.titlebar.tools")
        }
    }

    private var canUseToolbarTools: Bool {
        workspace.destination.paneKind != nil && workspace.maximizedPaneID == nil &&
            workspace.canInteractWithWorkPanel
    }

    private var toolsAreVisible: Bool {
        workspace.isWorkPanelShown || workspace.isNewTabPagePresented || workspace.isPanelGalaxyPresented ||
            (!workspace.isSummaryPanelCollapsed && ConversationSummaryCard.canShowInWorkPanel(workspace: workspace))
    }

    private func toggleTools() {
        guard canUseToolbarTools else { return }
        if toolsAreVisible {
            workspace.setPanelCollapsed(true)
            workspace.setNewTabPagePresented(false)
            workspace.setPanelGalaxyPresented(false)
            if workspace.layout.workTabs.isEmpty {
                workspace.setSummaryPanelCollapsed(true)
            }
        } else if workspace.canToggleWorkPanel {
            workspace.setPanelCollapsed(false)
        } else if ConversationSummaryCard.canShowInWorkPanel(workspace: workspace) {
            workspace.setSummaryPanelCollapsed(false)
        } else {
            workspace.requestNewWorkTab()
        }
    }

    @ViewBuilder
    private var presentationNoticeBanner: some View {
        FusionMotionPresence(isPresented: workspace.presentationNotice != nil, style: .toast) {
            if let notice = workspace.presentationNotice {
                HStack(alignment: .top) {
                    NativeDismissibleNoticeStrip(identity: "presentationSave:\(notice)") {
                    Label(notice, systemImage: "rectangle.3.group.bubble")
                        .foregroundStyle(Spectrum.warning)
                    }
                    Spacer()
                    Button("Retry") { workspace.retryPresentationSave() }
                        .disabled(!workspace.canRetryPresentationSave)
                        .help(notice)
                        .accessibilityHint(notice)
                    if workspace.canRetryPresentationSave {
                        if !workspace.presentationSavingDisabled {
                            Button("Continue Without Saving Layouts") { workspace.continueWithoutSavingPresentation() }
                                .disabled(!workspace.canContinueWithoutSavingPresentation)
                                .help(notice)
                        }
                    }
                }
                .font(.callout)
                .padding(10)
            }
        }
    }

    @ViewBuilder
    private var workspaceErrorBanner: some View {
        FusionMotionPresence(isPresented: presentedError != nil, style: .toast) {
            if let error = presentedError {
                NativeDismissibleNoticeStrip(identity: "workspaceError:\(error)", onDismiss: dismissWorkspaceError) {
                HStack(alignment: .top) {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(Spectrum.warning)
                        .textSelection(.enabled)
                    Spacer()
                }
                .padding(Spectrum.Space.md)
                .background(Spectrum.raised)
                }
                .fusionErrorShake(trigger: workspaceErrorShakeCount)
            }
        }
        .onChange(of: presentedError) { _, next in
            if next != nil { workspaceErrorShakeCount += 1 }
        }
    }

    @ViewBuilder
    private var chatDeletionBanner: some View {
        if let progress = workspace.chatDeletionProgress {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(progress.statusText).lineLimit(1)
                Spacer()
                Text("Waiting for any active response to finish stopping.")
                    .foregroundStyle(.secondary)
            }
            .padding(12)
            .background(Spectrum.raised)
            .accessibilityIdentifier("workspace.chatDeletionProgress")
        } else if let error = workspace.chatDeletionError {
            NativeDismissibleNoticeStrip(identity: "chatDeletionError:\(error)", onDismiss: {
                workspace.dismissChatDeletionError()
            }) {
            HStack(alignment: .top) {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Spectrum.warning)
                    .textSelection(.enabled)
                Spacer()
            }
            .padding(12)
            .background(Spectrum.raised)
            .accessibilityIdentifier("workspace.chatDeletionError")
            }
        }
    }

    private func dismissWorkspaceError() {
        if quitCoordinator.errorMessage != nil {
            quitCoordinator.dismissError()
            return
        }
        if !projectServices.localProjectAdmissionSuspended {
            projectServices.cleanupWarning = nil
            workspace.projects?.errorMessage = nil
        }
        workspace.errorMessage = nil
    }

    private var galaxyContent: WorkspaceGalaxyContent {
        guard !projectServices.localProjectAdmissionSuspended,
              let profileID = deviceServices.profileID, let windowID = workspace.projects?.windowID else {
            return .init(id: "memory-unavailable", makeView: {
                AnyView(UnavailableFeatureView(title: "Memory Vault", symbol: NavigationDestination.memory.symbol,
                    detail: "The local profile must finish loading before choosing a Memory vault.",
                    phase: "Local Memory unavailable"))
            })
        }
        return .init(id: "memory-\(profileID.rawValue)-\(windowID)", makeView: {
            AnyView(NativeMemoryVaultDestinationView(profileID: profileID, windowID: windowID,
                budget: projectServices.budget, bookmarks: memoryVaults, editorState: memoryEditor)
                .environment(quitCoordinator))
        })
    }

    @ViewBuilder
    private func accountRavenContent(_ controller: NativeAccountRavenController) -> some View {
        if controller.showsLegacyChat && controller.shouldShowInSidebar {
            NativeRavenChatView(controller: controller)
        } else {
            NativeAccountRavenChatPane(controller: controller, identity: ravenIdentity)
        }
    }

    private var destinationContent: some View {
        Group {
            if showsAccountRaven, let accountRavenController {
                if accountRavenController.presentationMatches(ravenConnection?.connected?.credentialKey) {
                    accountRavenContent(accountRavenController)
                        .environment(\.homeRavenScrollAnchor, homeBriefEnabled ? homeRavenScrollAnchor : nil)
                } else {
                    ProgressView("Checking Cloud account…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else if ravenVisibilityEnabled, workspace.isRavenSelected, let ravenController,
                      (ravenDestination == .paired || (workspace.isPairedRavenSelected && ravenController.isLinked)) {
                NativeRavenChatView(controller: ravenController, onOpenSettings: {
                    openWindow(id: FusionSettingsView.windowID)
                })
            } else {
                WorkspaceCanvasView(workspace: workspace, localWorker: deviceServices.localWorker, galaxy: galaxyContent)
                    .environment(\.workspaceUsesChatToolbar, true)
            }
        }
    }
}

private struct VisibleFullScreenToolbar: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        if #available(macOS 15, *) {
            content.windowToolbarFullScreenVisibility(.visible)
        } else {
            content
        }
    }
}

private struct WorkspaceWindowTitleVisibility: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        if #available(macOS 15, *) {
            content.toolbar(removing: .title)
        } else {
            content
        }
    }
}

private struct NativeChatNotificationObserver: ViewModifier {
    let workspace: WorkspaceStore
    @Environment(NativeDeviceServices.self) private var deviceServices
    @Environment(NativeSettingsWorkspaceRouter.self) private var settingsRouter: NativeSettingsWorkspaceRouter?
    @Environment(\.chatNotifications) private var chatNotifications

    func body(content: Content) -> some View {
        let reviewAccess = workspace.agentAccess
        let reviewID = reviewAccess.pendingReview?.id
            ?? reviewAccess.pendingCommandReview?.id
            ?? reviewAccess.pendingExternalActionReview?.id
        content
            .onChange(of: reviewID) { _, _ in
                guard let pending = reviewAccess.pendingChatReviewNotification,
                      let chatNotifications else { return }
                Task { @MainActor [weak reviewAccess] in
                    await chatNotifications.notify(kind: .approval, ownerID: pending.ownerID,
                        threadID: pending.threadID, eventID: pending.id.uuidString.lowercased(),
                        stillCurrent: { reviewAccess?.pendingChatReviewNotification?.id == pending.id })
                }
            }
            .onChange(of: workspace.notificationSelectedChatIDs) { _, _ in
                settingsRouter?.retryPendingNotificationChat(currentOwnerID: deviceServices.profileID)
            }
            .onChange(of: workspace.hasPendingConfirmation) { _, pending in
                if !pending { settingsRouter?.retryPendingNotificationChat(currentOwnerID: deviceServices.profileID) }
            }
    }
}

extension EnvironmentValues {
    @Entry var agentRunStopCoordinator: NativeAgentRunStopCoordinator? = nil
}
