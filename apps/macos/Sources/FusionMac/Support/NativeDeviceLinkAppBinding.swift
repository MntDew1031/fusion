import FusionCore
import Observation
import SwiftUI

#if !FUSION_QA_PROFILE || FUSION_QA_DEVICE_LINK
@MainActor
final class NativeDeviceLinkAppBinding {
    typealias MakeWorkspace = @MainActor (NativeChatLibraryService, NativeProjectServices) -> WorkspaceStore
    private var started = false
    private var observedProfile: LocalProfileID?
    private weak var checkedHostedSession: NativeHostedSession?

    func start(host: NativeDeviceLinkHost, deviceServices: NativeDeviceServices,
               connection: NativeConnectionStore, router: NativeSettingsWorkspaceRouter,
               quit: NativeQuitCoordinator, agentStop: NativeAgentRunStopCoordinator,
               notifications: NativeChatNotificationCoordinator, models: NativeDeviceLinkModelCatalogSource,
               makeWorkspace: @escaping MakeWorkspace) {
        guard !started else { return }
        started = true
        host.endChatAccess = { [weak router] end in router?.endPhoneChatAccess(end) }
        observe(host: host, deviceServices: deviceServices, connection: connection, router: router, quit: quit,
            agentStop: agentStop, notifications: notifications, models: models, makeWorkspace: makeWorkspace)
    }

    private func observe(host: NativeDeviceLinkHost, deviceServices: NativeDeviceServices,
                         connection: NativeConnectionStore, router: NativeSettingsWorkspaceRouter,
                         quit: NativeQuitCoordinator, agentStop: NativeAgentRunStopCoordinator,
                         notifications: NativeChatNotificationCoordinator, models: NativeDeviceLinkModelCatalogSource,
                         makeWorkspace: @escaping MakeWorkspace) {
        let profileID = withObservationTracking {
            _ = connection.connected?.credentialKey
            _ = connection.hostedSession?.deviceLinkGrantID
            _ = connection.hostedSession?.advertisesDeviceLink
            _ = connection.hostedSession?.canUseDeviceLinkRelay
            return deviceServices.state == .ready ? deviceServices.profileID : nil
        } onChange: { [weak self, weak host, weak deviceServices, weak connection, weak router, weak quit, weak agentStop, weak notifications] in
            // Observation fires before the mutation, so read the whole settled
            // authorization on the next main-actor turn.
            Task { @MainActor in
                guard let self, let host, let deviceServices, let connection, let router, let quit, let agentStop, let notifications else { return }
                self.observe(host: host, deviceServices: deviceServices, connection: connection, router: router, quit: quit,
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
        }, start: { [weak host, weak deviceServices, weak router, weak quit, weak agentStop, weak notifications] request, isCurrent in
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
            binding.start(host: host, deviceServices: deviceServices, connection: connection, router: router,
                quit: quit, agentStop: agentStop, notifications: notifications, models: models, makeWorkspace: makeWorkspace)
        }
    }
}
#endif
