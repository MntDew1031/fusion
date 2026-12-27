import FusionCore
import Observation
import SwiftUI

#if !FUSION_QA_PROFILE || FUSION_QA_DEVICE_LINK
@MainActor
final class NativeDeviceLinkAppBinding {
    typealias MakeWorkspace = @MainActor (NativeChatLibraryService, NativeProjectServices) -> WorkspaceStore
    private var started = false
    private var observedProfile: LocalProfileID?
    private weak var observedLibrary: NativeChatLibraryService?
    private var libraryObservation = UUID()
    private weak var checkedHostedSession: NativeHostedSession?
    private var sharedMultiplexer: (binding: NativeDeviceLinkBinding, grantID: UUID, multiplexer: NativeDeviceLinkStreamMultiplexer)?

    private func sharedRelay(for hosted: NativeHostedSession) -> (any NativeDeviceLinkRelaying)? {
        guard let upstream = hosted.deviceLinkRelay() else {
            sharedMultiplexer = nil
            return nil
        }
        let grantID = hosted.deviceLinkGrantID
        if let existing = sharedMultiplexer, existing.binding == upstream.binding, existing.grantID == grantID {
            return existing.multiplexer.makeClient()
        }
        let multiplexer = NativeDeviceLinkStreamMultiplexer(upstream: upstream)
        sharedMultiplexer = (upstream.binding, grantID, multiplexer)
        return multiplexer.makeClient()
    }

    func start(host: NativeDeviceLinkHost, raven: NativeRavenController? = nil, deviceServices: NativeDeviceServices,
               connection: NativeConnectionStore, router: NativeSettingsWorkspaceRouter,
               quit: NativeQuitCoordinator, agentStop: NativeAgentRunStopCoordinator,
               notifications: NativeChatNotificationCoordinator, models: NativeDeviceLinkModelCatalogSource,
               makeWorkspace: @escaping MakeWorkspace) {
        guard !started else { return }
        started = true
        host.endChatAccess = { [weak router] end in router?.endPhoneChatAccess(end) }
        host.relayFactory = { [weak self] hosted in self?.sharedRelay(for: hosted) }
        raven?.relayFactory = { [weak self] hosted in self?.sharedRelay(for: hosted) }
        observe(host: host, raven: raven, deviceServices: deviceServices, connection: connection, router: router, quit: quit,
            agentStop: agentStop, notifications: notifications, models: models, makeWorkspace: makeWorkspace)
    }

    func watchLibrary(_ library: NativeChatLibraryService?, host: NativeDeviceLinkHost, router: NativeSettingsWorkspaceRouter) {
        guard observedLibrary !== library else { return }
        observedLibrary = library
        libraryObservation = UUID()
        if let library { observeLibrary(library, host: host, router: router, observation: libraryObservation) }
    }

    /// Tells the host that the list may be different. A running reply changes the library often, so
    /// this looks again only after a pause. The host reads the list itself, and only for an open one.
    private func observeLibrary(_ library: NativeChatLibraryService, host: NativeDeviceLinkHost,
                                router: NativeSettingsWorkspaceRouter, observation: UUID) {
        withObservationTracking {
            _ = library.state
            _ = library.threads
            _ = library.archivedChatIDs
            _ = router.linkedLibraryActivity(library)
        } onChange: { [weak self, weak library, weak host, weak router] in
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                guard let self, let library, let host, let router, self.libraryObservation == observation else { return }
                self.observeLibrary(library, host: host, router: router, observation: observation)
                host.libraryMayHaveChanged()
            }
        }
    }

    private func observe(host: NativeDeviceLinkHost, raven: NativeRavenController?, deviceServices: NativeDeviceServices,
                         connection: NativeConnectionStore, router: NativeSettingsWorkspaceRouter,
                         quit: NativeQuitCoordinator, agentStop: NativeAgentRunStopCoordinator,
                         notifications: NativeChatNotificationCoordinator, models: NativeDeviceLinkModelCatalogSource,
                         makeWorkspace: @escaping MakeWorkspace) {
        let profileID = withObservationTracking {
            _ = connection.connected?.credentialKey
            _ = connection.hostedSession?.deviceLinkGrantID
            _ = connection.hostedSession?.advertisesDeviceLink
            _ = connection.hostedSession?.advertisesDeviceLinkRaven
            _ = connection.hostedSession?.canUseDeviceLinkRelay
            _ = deviceServices.chats
            return deviceServices.state == .ready ? deviceServices.profileID : nil
        } onChange: { [weak self, weak host, weak raven, weak deviceServices, weak connection, weak router, weak quit, weak agentStop, weak notifications] in
            // Observation fires before the mutation, so read the whole settled
            // authorization on the next main-actor turn.
            Task { @MainActor in
                guard let self, let host, let deviceServices, let connection, let router, let quit, let agentStop, let notifications else { return }
                self.observe(host: host, raven: raven, deviceServices: deviceServices, connection: connection, router: router, quit: quit,
                    agentStop: agentStop, notifications: notifications, models: models, makeWorkspace: makeWorkspace)
            }
        }
#if !FUSION_QA_DEVICE_LINK
        if let hosted = connection.hostedSession, checkedHostedSession !== hosted {
            checkedHostedSession = hosted
            if hosted.handshake == nil { hosted.checkConnection(checkEvents: false) }
        }
#endif
        host.bind(connection: connection, profileID: profileID, projects: { [weak deviceServices] in
            guard let profileID, let deviceServices, deviceServices.state == .ready,
                  deviceServices.profileID == profileID, let projects = deviceServices.projects else { return [] }
            let choices = try await NativeSettingsWorkspaceRouter.phoneProjects(profileID: profileID, projectServices: projects)
            guard deviceServices.state == .ready, deviceServices.profileID == profileID,
                  deviceServices.projects === projects else { return [] }
            return choices
        }, models: { [weak deviceServices] in
#if FUSION_QA_DEVICE_LINK
            return .empty
#else
            guard let profileID, let deviceServices, deviceServices.state == .ready,
                  deviceServices.profileID == profileID else { return .empty }
            return models.catalog(profile: profileID)
#endif
        }, library: .init(isReady: { [weak deviceServices] in
            guard let profileID, let deviceServices, deviceServices.state == .ready, deviceServices.profileID == profileID,
                  let library = deviceServices.chats, library.isReady, library.usesFolderStorage else { return false }
            return NativeLinkedLibraryConsent.wasExplained(to: profileID)
        }, load: { [weak deviceServices, weak router] shared in
            guard let profileID, let deviceServices, let router, deviceServices.state == .ready,
                  deviceServices.profileID == profileID, let projects = deviceServices.projects,
                  let library = deviceServices.chats else { return nil }
            let sources = await router.linkedLibrarySources(profileID: profileID, projectServices: projects,
                                                            library: library, sharedProjectIDs: shared)
            guard deviceServices.state == .ready, deviceServices.profileID == profileID,
                  deviceServices.projects === projects, deviceServices.chats === library else { return nil }
            return sources
        }, wasExplained: { profileID.map { NativeLinkedLibraryConsent.wasExplained(to: $0) } ?? true },
           explain: { if let profileID { NativeLinkedLibraryConsent.markExplained(to: profileID) } },
           historyVersion: { [weak deviceServices, weak quit] thread in
               guard let profileID, let deviceServices, quit?.isQuitting == false,
                     deviceServices.state == .ready, deviceServices.profileID == profileID,
                     let library = deviceServices.chats, library.ownerID == profileID else { return nil }
               return library.linkedHistoryVersion(threadID: thread)
           }, readHistory: { [weak deviceServices, weak quit] thread, version, before in
               guard let profileID, let deviceServices, quit?.isQuitting == false,
                     deviceServices.state == .ready, deviceServices.profileID == profileID,
                     let library = deviceServices.chats, library.ownerID == profileID else {
                   throw NativeChatLibraryServiceError.staleSelection
               }
               let page = try await library.linkedHistoryPage(threadID: thread, version: version, before: before)
               guard deviceServices.state == .ready, deviceServices.profileID == profileID,
                     deviceServices.chats === library, quit?.isQuitting == false else {
                   throw NativeChatLibraryServiceError.staleSelection
               }
               return page
           }), start: { [weak host, weak deviceServices, weak router, weak quit, weak agentStop, weak notifications] request, isCurrent in
            guard let profileID, let deviceServices, let host, let router, let quit, let agentStop, let notifications,
                  deviceServices.state == .ready, deviceServices.profileID == profileID,
                  let projects = deviceServices.projects, let library = deviceServices.chats, !quit.isQuitting else {
                throw NativePhoneRunAdmissionError(.deviceOff)
            }
            return try await router.startPhoneRun(request, profileID: profileID, projectServices: projects, library: library,
                host: host, quit: quit, agentStop: agentStop, notifications: notifications, makeWorkspace: makeWorkspace) {
                isCurrent() && !quit.isQuitting && deviceServices.state == .ready &&
                    deviceServices.profileID == profileID && deviceServices.projects === projects && deviceServices.chats === library
            }
        })
        watchLibrary(deviceServices.chats, host: host, router: router)
        raven?.bind(connection: connection)
        if observedProfile != profileID {
            observedProfile = profileID
            if profileID != nil {
                Task { [weak host] in await host?.refreshProjects() }
            }
        }
    }
}

struct NativeDeviceLinkAppHookup: ViewModifier {
    let host: NativeDeviceLinkHost
    var raven: NativeRavenController? = nil
    let binding: NativeDeviceLinkAppBinding
    let deviceServices: NativeDeviceServices
    let connection: NativeConnectionStore
    let router: NativeSettingsWorkspaceRouter
    let quit: NativeQuitCoordinator
    let agentStop: NativeAgentRunStopCoordinator
    let notifications: NativeChatNotificationCoordinator
    let models: NativeDeviceLinkModelCatalogSource
    let makeWorkspace: NativeDeviceLinkAppBinding.MakeWorkspace

    func body(content: Content) -> some View {
        content.task {
            binding.start(host: host, raven: raven, deviceServices: deviceServices, connection: connection, router: router,
                quit: quit, agentStop: agentStop, notifications: notifications, models: models, makeWorkspace: makeWorkspace)
        }
    }
}
#endif
