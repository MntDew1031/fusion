import FusionCore
import SwiftUI

struct FusionMacApp: App {
    @NSApplicationDelegateAdaptor(NativeApplicationDelegate.self) private var applicationDelegate
#if FUSION_QA_PROFILE
    @State private var chatGPTConnections: NativeChatGPTConnectionStore? = nil
    @State private var connection = NativeQAProfile.connection()
    @State private var modelConnections = NativeQAProfile.models()
#if FUSION_CHATSTORE_69E_QA_PROFILE
    @State private var subscriptions = NativeCodexSubscriptionStore(chatstoreFixture: ())
#else
    @State private var subscriptions = NativeCodexSubscriptionStore(
        factory: { throw NativeQAProfile.Disabled() }, openBrowser: { _ in false })
#endif
    @State private var claudeSubscription = NativeClaudeSubscriptionStore(
        factory: { throw NativeQAProfile.Disabled() }, openBrowser: { _ in false })
    @State private var deviceServices = NativeQAProfile.device()
#else
    @State private var chatGPTConnections: NativeChatGPTConnectionStore? = NativeChatGPTConnectionStore()
    @State private var connection = NativeConnectionStore(serverDefaults: .standard)
    @State private var modelConnections = NativeModelConnectionStore.production()
    @State private var subscriptions = NativeCodexSubscriptionStore()
    @State private var claudeSubscription = NativeClaudeSubscriptionStore()
    @State private var deviceServices = NativeDeviceServices(sshPTYRecords: .live, namedModelUsage: true)
#endif
    @State private var vaultSync = NativeVaultSyncDriver()
    @State private var chatSync = NativeChatSyncDriver()
    @State private var chatModels = NativeChatModelSelectionStore()
    @State private var subscriptionStartup = NativeSubscriptionStartupRestorer()
    @State private var settingsRouter = NativeSettingsWorkspaceRouter()
#if !FUSION_QA_PROFILE || FUSION_QA_DEVICE_LINK
    @State private var linkedPhones = NativeDeviceLinkHost(localSuppression: .standard, names: .application())
    @State private var ravenController = NativeRavenController()
    @State private var accountRavenController = NativeAccountRavenController()
    @State private var linkedPhonesBinding = NativeDeviceLinkAppBinding()

    private var linkedPhoneModels: NativeDeviceLinkModelCatalogSource {
        .init(selection: chatModels, local: modelConnections, codex: subscriptions,
              claude: claudeSubscription, chatGPT: chatGPTConnections)
    }
#endif
#if FUSION_QA_PROFILE
    @State private var chatNotifications = NativeChatNotificationCoordinator(
        center: NativeInertChatNotificationCenter(), isActive: { true }, isEnabled: { _ in false })
#else
    @State private var chatNotifications = NativeChatNotificationCoordinator(
        center: NativeSystemChatNotificationCenter(), isActive: { NSApp.isActive },
        isEnabled: { NativeChatNotificationPreferences.enabled($0) })
#endif
    @State private var agentRunStop = NativeAgentRunStopCoordinator()
    @State private var agentWorkerStopID: UUID?
#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
#if FUSION_QA_PROFILE
    @State private var macLinks: NativeMacLinkedDevices? = NativeMacLinkedDevices()
#else
    @State private var macLinks = NativeMacLinkedDevices.production()
#endif
    private var macLinkScope: NativeMacLinkedDevices.Scope {
        .init(profile: deviceServices.state == .ready ? deviceServices.profileID : nil,
              credential: connection.connected?.credentialKey)
    }

#if !FUSION_QA_PROFILE
    private struct MacLinkWebInput: Equatable {
        let scope: NativeMacLinkedDevices.Scope
        let settingsGeneration: UUID
        let grantGeneration: UUID?
        let handshake: NativeHostedHandshake?
    }

    private var macLinkWebInput: MacLinkWebInput? {
        guard let macLinks, macLinks.usesLocalSettings, macLinks.isEnabled, macLinkScope.profile != nil else { return nil }
        return .init(scope: macLinkScope, settingsGeneration: macLinks.generation,
                     grantGeneration: connection.hostedSession?.deviceLinkGrantID,
                     handshake: connection.hostedSession?.handshake)
    }

    private func refreshMacLinkWebAuthority() async {
        guard let input = macLinkWebInput else { return }
        let access = await connection.linkedMacAccountAccess()
        guard !Task.isCancelled, macLinkWebInput == input else { return }
        macLinks?.updateLocalWebAuthority(access, generation: input.grantGeneration, for: input.scope)
    }
#endif

    private func bindMacLinkScope(_ scope: NativeMacLinkedDevices.Scope) {
        guard let macLinks else { return }
#if !FUSION_QA_PROFILE
        macLinks.bindLocalWebPermission(canOffer: { [weak connection] in
            connection?.canOfferLinkedMacDeviceLinkPermission == true
        }, open: { [weak connection] in
            connection?.offerLinkedMacDeviceLinkPermission()
        })
        let models = linkedPhoneModels
        let quit = applicationDelegate.quitCoordinator
        let makeWorkspace = makeLinkedPhoneWorkspace
        let profile = scope.profile
        macLinks.bindLocalCatalog(ownerIsCurrent: { [weak deviceServices] in
            guard let deviceServices else { return false }
            return deviceServices.state == .ready && deviceServices.profileID == profile
        }) { [weak deviceServices, weak settingsRouter, weak quit, weak agentRunStop, weak chatNotifications] profile, isCurrent, shares in
            guard let deviceServices, let settingsRouter, deviceServices.state == .ready,
                  deviceServices.profileID == profile, let projects = deviceServices.projects,
                  let chats = deviceServices.chats else { return nil }
            let ownerIsCurrent: @MainActor () -> Bool = { [weak deviceServices, weak projects, weak chats] in
                guard let deviceServices, let projects, let chats else { return false }
                return deviceServices.state == .ready && deviceServices.profileID == profile &&
                    deviceServices.projects === projects && deviceServices.chats === chats
            }
            return NativeMacWorkspaceCatalog(owner: profile, router: settingsRouter, projects: projects, library: chats,
                isCurrent: { isCurrent() && ownerIsCurrent() }, sharedProjectIDs: shares, remoteRuns: .init(models: {
                    isCurrent() && ownerIsCurrent() ? models.catalog(profile: profile) : .empty
                }, start: { [weak settingsRouter, weak projects, weak chats, weak quit, weak agentRunStop, weak chatNotifications] host, request, linkIsCurrent in
                    guard ownerIsCurrent(), isCurrent(), linkIsCurrent(), let settingsRouter, let projects, let chats, let quit,
                          let agentRunStop, let chatNotifications, !quit.isQuitting else {
                        throw NativePhoneRunAdmissionError(.deviceOff)
                    }
                    return try await settingsRouter.startPhoneRun(request, profileID: profile, projectServices: projects,
                        library: chats, host: host, quit: quit, agentStop: agentRunStop,
                        notifications: chatNotifications, makeWorkspace: makeWorkspace, macOwnerIsCurrent: ownerIsCurrent) {
                        ownerIsCurrent() && isCurrent() && linkIsCurrent() && !quit.isQuitting
                    }
                }))
        }
        macLinks.bindLocalProjectSource { [weak deviceServices] profile in
            guard let deviceServices, deviceServices.state == .ready, deviceServices.profileID == profile,
                  let projects = deviceServices.projects else { return [] }
            let choices = try await NativeSettingsWorkspaceRouter.phoneProjects(profileID: profile, projectServices: projects)
            guard deviceServices.state == .ready, deviceServices.profileID == profile,
                  deviceServices.projects === projects else { return [] }
            return choices
        }
#endif
        macLinks.bind(scope)
    }
#endif
    @State private var updates = NativeUpdateController.shared
    @AppStorage(NativeAppearance.storageKey) private var appearance = NativeAppearance.system
    @State private var systemAppearance = NativeSystemAppearance()

    private var macLinkProofColorScheme: ColorScheme? {
#if DEBUG && !FUSION_RELEASE_BUILD
        macLinks?.fixtureColorScheme
#else
        nil
#endif
    }

    private var selectedColorScheme: ColorScheme {
        appearance == .system ? systemAppearance.colorScheme : appearance.colorScheme
    }

    private var workspaceColorScheme: ColorScheme {
        if let macLinkProofColorScheme { return macLinkProofColorScheme }
#if FUSION_VISUAL_QA_PROFILE
        if let captureAppearance = Native79EVisualEvidence.captureAppearance {
            return captureAppearance.colorScheme
        }
#endif
        return selectedColorScheme
    }

    var body: some Scene {
        WindowGroup("Fusion", id: "workspace", for: UUID.self) { sceneID in
            Group {
                switch deviceServices.state {
                case .loading:
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("Opening local Fusion data…")
                            .foregroundStyle(.secondary)
                    }
                    .frame(minWidth: 760, minHeight: 540)
                    .task {
                        applicationDelegate.bindDeviceServices(deviceServices)
                        await deviceServices.start()
                    }
                case .failed(let message):
                    NativeLocalDataFailureView(message: message, retry: { deviceServices.retry() })
                case .ready:
                    if let projects = deviceServices.projects, let chats = deviceServices.chats {
                        workspaceView(sceneID: sceneID)
                            .environment(projects)
                            .environment(chats)
                    }
                }
            }
            .environment(connection)
            .environment(vaultSync)
            .environment(chatSync)
            .onChange(of: chatSync.input(connection: connection, library: deviceServices.chats), initial: true) { _, key in
                chatSync.activate(key, connection: connection, library: deviceServices.chats)
            }
            .onChange(of: deviceServices.chats?.generation) { _, _ in chatSync.checkSoon() }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
                chatSync.checkSoon()
            }
#if !FUSION_QA_PROFILE
            .task(id: deviceServices.profileID) {
                if let profile = deviceServices.profileID { NativeMemoryGalaxyBookmarks.shared.load(profile) }
            }
            .onChange(of: vaultSync.key(profile: deviceServices.profileID, connection: connection, bookmarks: .shared), initial: true) { _, key in
                vaultSync.activate(key, connection: connection, vaults: .shared)
            }
#endif
            .environment(modelConnections)
            .environment(chatModels)
            .environment(subscriptions)
            .environment(claudeSubscription)
            .environment(\.chatGPTConnections, chatGPTConnections)
            .environment(deviceServices)
#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
            .environment(\.macLinks, macLinks)
            .onChange(of: macLinkScope, initial: true) { _, scope in bindMacLinkScope(scope) }
#if !FUSION_QA_PROFILE
            .task(id: macLinkWebInput) { await refreshMacLinkWebAuthority() }
#endif
#if DEBUG && !FUSION_RELEASE_BUILD
            .task { await macLinks?.runFixtureCommands() }
#endif
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                macLinks?.finish()
            }
#endif
            .environment(applicationDelegate.quitCoordinator)
            .environment(\.agentRunStopCoordinator, agentRunStop)
            .environment(updates)
            .environment(settingsRouter)
            .environment(\.chatNotifications, chatNotifications)
#if !FUSION_QA_PROFILE || FUSION_QA_DEVICE_LINK
            .environment(linkedPhones)
            .environment(ravenController)
            .modifier(NativeAccountRavenAppHookup(controller: accountRavenController, connection: connection,
                                                   ravenVisibilityEnabled: ravenController.ravenVisibilityEnabled))
            .modifier(NativeDeviceLinkAppHookup(host: linkedPhones, raven: ravenController, binding: linkedPhonesBinding,
                deviceServices: deviceServices, connection: connection, router: settingsRouter,
                quit: applicationDelegate.quitCoordinator, agentStop: agentRunStop,
                notifications: chatNotifications, models: linkedPhoneModels, makeWorkspace: makeLinkedPhoneWorkspace))
            .task(id: deviceServices.state == .ready) {
#if !FUSION_QA_PROFILE
                guard Bundle.main.bundleURL.pathExtension == "app", deviceServices.state == .ready, let library = deviceServices.chats else { return }
                NativeSystemNotificationDelegate.setOpenChat { [weak settingsRouter, weak deviceServices] ownerID, threadID in
                    guard let settingsRouter, let deviceServices, let library = deviceServices.chats,
                          library.state == .ready, library.ownerID == ownerID,
                          library.thread(id: threadID) != nil else { return }
                    settingsRouter.openNotificationChat(ownerID: ownerID, threadID: threadID, currentOwnerID: deviceServices.profileID)
                }
                NativeSystemNotificationDelegate.installIfNeeded()
                library.onCompletedReply = { [weak chatNotifications] ownerID, threadID, eventID in
                    Task { @MainActor in
                        await chatNotifications?.notify(kind: .reply, ownerID: ownerID,
                            threadID: threadID, eventID: eventID)
                    }
                }
#endif
            }
#endif
            .modifier(NativeSetupGuideAutomaticPresentation(device: deviceServices, models: modelConnections))
#if FUSION_VISUAL_QA_PROFILE
            .modifier(Native77MVisualWindowPresentation(ready: deviceServices.state == .ready))
#endif
#if FUSION_RECOVERY_74C_QA_PROFILE
            .task { Native74CRecoveryQA.start() }
#endif
            .task { await updates.startAutomaticChecks() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
                .merge(with: NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification))) { _ in
                Task { await updates.checkIfDue() }
            }
            .task {
#if !FUSION_QA_PROFILE || FUSION_QA_DEVICE_LINK
                let phones: NativeDeviceLinkHost? = linkedPhones
#else
                let phones: NativeDeviceLinkHost? = nil
#endif
                connection.rememberedConsent = { [weak chatSync, weak deviceServices, weak connection, weak phones] account in
                    let library = deviceServices?.chats
                    var scopes: Set<NativeHostedConsentScope> = []
                    if connection?.needsFreshChatSyncOptIn(for: account.issuer) == false,
                       await chatSync?.wantsChatSyncConsent(for: account, library: library) == true {
                        scopes.insert(.chatSync)
                    }
                    guard deviceServices?.chats === library else { return [] }
                    if phones?.wantsDeviceLinkConsent(for: account) == true { scopes.insert(.deviceLink) }
                    return scopes
                }
                connection.startSessionRenewal()
            }
            .onChange(of: deviceServices.localWorker.map(ObjectIdentifier.init), initial: true) { _, _ in
                guard agentWorkerStopID == nil, let worker = deviceServices.localWorker else { return }
                let id = UUID()
                _ = agentRunStop.register(id: id, owner: worker,
                    isActive: { [weak worker] in worker?.hasActiveAgentRuns == true },
                    begin: { [weak worker] in _ = worker?.prepareForQuit(id) },
                    drain: { [weak worker] in await worker?.drainForQuit(id) ?? true },
                    end: { [weak worker] in worker?.cancelQuit(id) })
                agentWorkerStopID = id
            }
            .task { applicationDelegate.bindSubscriptions(subscriptions) }
            .task { applicationDelegate.bindClaudeSubscription(claudeSubscription) }
            .task {
                if let chatGPTConnections { applicationDelegate.bindChatGPTConnections(chatGPTConnections) }
            }
#if !FUSION_CUSTOM_CATALOG_QA_PROFILE
            .task(id: deviceServices.state == .ready) {
                guard deviceServices.state == .ready else { return }
                // Keep vendor package and signature checks off the initial
                // device bootstrap path. Existing account admission still runs.
                await Task.yield()
                guard !Task.isCancelled, deviceServices.state == .ready else { return }
                subscriptionStartup.restoreOnce(codex: {
                    if let chatGPTConnections {
                        chatGPTConnections.startUnifiedMigration(legacy: subscriptions)
                    } else {
                        subscriptions.reconnectSavedAccount()
                    }
                }, claude: {
                    claudeSubscription.reconnectSavedAccount()
                })
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
#if !FUSION_QA_PROFILE
                Task { await NativeVendorProgramSettings.shared.prepareOnce() }
#endif
                if chatGPTConnections == nil { subscriptions.refreshModelsIfStale() }
                claudeSubscription.refreshSavedAccountIfNeeded()
                claudeSubscription.refreshModelsIfStale()
                if let owner = chatGPTConnections, let id = owner.activeMergedRegistrationID {
                    owner.connection(for: id)?.refreshModelsIfStale()
                }
            }
#endif
            .preferredColorScheme(workspaceColorScheme)
            .tint(Spectrum.accent)
        }
        .defaultSize(width: 1240, height: 820)
        .windowToolbarStyle(.unifiedCompact(showsTitle: false))
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About Fusion") {
                    NativeAppIcon.showAbout()
                }
            }
            WorkspaceSidebarCommands()
            WorkspaceCommands(projectServices: deviceServices.projects, settingsRouter: settingsRouter,
                agentRunStop: agentRunStop, quitCoordinator: applicationDelegate.quitCoordinator)
            FusionSettingsCommands()
            NativeSetupGuideCommands()
#if DEBUG && !FUSION_RELEASE_BUILD
            CommandMenu("Developer") {
                Button("Direct Mac connections…") {
                    Task {
                        do { try await NativeMacPeerConsentPreview.open() }
                        catch { NSAlert(error: error).runModal() }
                    }
                }
            }
#endif
#if FUSION_VISUAL_QA_PROFILE
            Native77MVisualWindowCommands()
#endif
        }

        Window(FusionSettingsView.windowTitle, id: FusionSettingsView.windowID) {
            FusionSettingsView(browserProfileID: deviceServices.profileID?.rawValue.uuidString.lowercased(),
                modelUsage: deviceServices.chats?.modelUsage, extensions: deviceServices.chats?.extensions, chats: deviceServices.chats)
                .environment(settingsRouter)
#if !FUSION_QA_PROFILE || FUSION_QA_DEVICE_LINK
                .environment(linkedPhones)
                .environment(ravenController)
                .modifier(NativeAccountRavenAppHookup(controller: accountRavenController, connection: connection,
                                                   ravenVisibilityEnabled: ravenController.ravenVisibilityEnabled))
                .modifier(NativeDeviceLinkAppHookup(host: linkedPhones, raven: ravenController, binding: linkedPhonesBinding,
                    deviceServices: deviceServices, connection: connection, router: settingsRouter,
                    quit: applicationDelegate.quitCoordinator, agentStop: agentRunStop,
                    notifications: chatNotifications, models: linkedPhoneModels, makeWorkspace: makeLinkedPhoneWorkspace))
                .task(id: deviceServices.profileID) { await linkedPhones.refreshProjects() }
#endif
                .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
                    deviceServices.chats?.modelUsage?.refreshCalendar()
                }
                .environment(applicationDelegate.quitCoordinator)
                .environment(updates)
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
                    .merge(with: NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification))) { _ in
                    Task { await updates.checkIfDue() }
                }
                .environment(vaultSync)
                .environment(chatSync)
                .environment(deviceServices)
#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
                .environment(\.macLinks, macLinks)
                .onChange(of: macLinkScope, initial: true) { _, scope in bindMacLinkScope(scope) }
#if !FUSION_QA_PROFILE
                .task(id: macLinkWebInput) { await refreshMacLinkWebAuthority() }
#endif
#endif
                .environment(connection)
                .environment(modelConnections)
                .environment(chatModels)
                .environment(subscriptions)
                .environment(claudeSubscription)
            .environment(\.chatGPTConnections, chatGPTConnections)
                .task { applicationDelegate.bindSubscriptions(subscriptions) }
                .task { applicationDelegate.bindClaudeSubscription(claudeSubscription) }
            .task {
                if let chatGPTConnections {
                    applicationDelegate.bindChatGPTConnections(chatGPTConnections)
                    chatGPTConnections.startUnifiedMigration(legacy: subscriptions)
                }
            }
                .preferredColorScheme(macLinkProofColorScheme ?? selectedColorScheme)
                .tint(Spectrum.accent)
        }
        .defaultSize(width: FusionSettingsView.defaultWidth, height: FusionSettingsView.defaultHeight)
        .windowResizability(.contentMinSize)

        Window("Fusion Setup Guide", id: NativeSetupGuideView.windowID) {
            NativeSetupGuideWindow(router: settingsRouter)
                .environment(modelConnections)
                .environment(chatModels)
#if FUSION_VISUAL_QA_PROFILE
                .background(Native77MVisualWindowCapture(name: "model-setup"))
#endif
                .preferredColorScheme(selectedColorScheme)
                .tint(Spectrum.accent)
        }
        .windowResizability(.contentSize)
#if FUSION_VISUAL_QA_PROFILE
        Window("File Review QA", id: Native77MVisualWindowPresentation.reviewWindowID) {
            if let projects = deviceServices.projects {
                NativeAgentMutationReviewQAFixture()
                    .environment(projects)
                    .background(Native77MVisualWindowCapture(name: "file-review"))
                    .preferredColorScheme(selectedColorScheme)
                    .tint(Spectrum.accent)
            }
        }
        .windowResizability(.contentSize)
#endif
    }

#if !FUSION_QA_PROFILE || FUSION_QA_DEVICE_LINK
    @MainActor
    private func makeLinkedPhoneWorkspace(library: NativeChatLibraryService, projects: NativeProjectServices) -> WorkspaceStore {
        let workspace = WorkspaceStore(agentApprovalSettings: .shared, chatApprovalPreferences: .shared,
                                       isLinkedPhoneWorkspace: true)
        workspace.configureAgentLeases(projectServices: projects)
        workspace.bindChatModels(chatModels, local: modelConnections, codex: subscriptions,
                                 claude: claudeSubscription, chatGPT: chatGPTConnections)
        workspace.bindChatLibrary(library)
        let project = projects.makeWindow()
        project.reviewedFileCheckpoints = workspace.projectCheckpoints
        workspace.projects = project
        return workspace
    }
#endif

    @ViewBuilder private func workspaceView(sceneID: Binding<UUID?>) -> some View {
        if let presentations = deviceServices.presentations {
            WorkspaceSceneBootstrap(sceneID: sceneID, presentations: presentations)
        }
    }
}

#if FUSION_VISUAL_QA_PROFILE
private struct Native77MVisualWindowPresentation: ViewModifier {
    static let reviewWindowID = "agent-mutation-review-qa"

    let ready: Bool
    @Environment(\.openWindow) private var openWindow
    @State private var didOpen = false

    func body(content: Content) -> some View {
        content.onChange(of: ready, initial: true) { _, ready in
            guard ready, !didOpen else { return }
            let environment = ProcessInfo.processInfo.environment
            if environment["FUSION_QA_SETUP_GUIDE_STEP"] == "models" {
                didOpen = true
                openWindow(id: NativeSetupGuideView.windowID)
            } else if environment["FUSION_QA_77M_REVIEW"] == "1" {
                didOpen = true
                openWindow(id: Self.reviewWindowID)
            }
        }
    }
}

private struct Native77MVisualWindowCapture: NSViewRepresentable {
    let name: String

    func makeNSView(context: Context) -> CaptureView { CaptureView(name: name) }
    func updateNSView(_ view: CaptureView, context: Context) {}

    final class CaptureView: NSView {
        private let name: String

        init(name: String) {
            self.name = name
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { return nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard ProcessInfo.processInfo.environment["FUSION_QA_77M_CAPTURE"] == "1",
                  let window else { return }
            Task { @MainActor [weak window] in
                try? await Task.sleep(for: .seconds(1))
                guard let window, window.isVisible, let content = window.contentView else { return }
                content.layoutSubtreeIfNeeded()
                content.displayIfNeeded()
                let bounds = content.bounds
                guard let bitmap = content.bitmapImageRepForCachingDisplay(in: bounds) else { return }
                content.cacheDisplay(in: bounds, to: bitmap)
                guard let data = bitmap.representation(using: .png, properties: [:]) else { return }
                let appearance = window.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                    ? "dark" : "light"
                let output = NativeQAProfile.configuration.root.appendingPathComponent("\(name)-\(appearance).png")
                try? data.write(to: output, options: .withoutOverwriting)
            }
        }
    }
}

private struct Native77MVisualWindowCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(after: .help) {
            Button("File Review QA…") {
                openWindow(id: Native77MVisualWindowPresentation.reviewWindowID)
            }
        }
    }
}
#endif

private struct FusionSettingsCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") { openWindow(id: FusionSettingsView.windowID) }
                .keyboardShortcut(WorkspaceShortcut.settings.binding)
        }
    }
}
