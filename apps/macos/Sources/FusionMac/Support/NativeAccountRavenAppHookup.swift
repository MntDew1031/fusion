import AppKit
import FusionCore
import SwiftUI

struct NativeAccountRavenAppHookup: ViewModifier {
    let controller: NativeAccountRavenController
    let connection: NativeConnectionStore
    var ravenVisibilityEnabled = true

    private struct SessionInput: Equatable {
        let scope: NativeCredentialKey?
        let ravenVisibilityEnabled: Bool
        let generation: UUID?
        let advertised: Bool
        let supportsPrivacy: Bool
        let identitySupport: Bool?
    }

    private var input: SessionInput {
        let scope = connection.connected?.credentialKey
        guard let hosted = connection.hostedSession, hosted.credentialKey == scope else {
            return .init(scope: scope, ravenVisibilityEnabled: ravenVisibilityEnabled, generation: nil, advertised: false, supportsPrivacy: false, identitySupport: nil)
        }
        return .init(scope: scope, ravenVisibilityEnabled: ravenVisibilityEnabled, generation: hosted.accountRavenGrantID,
                     advertised: hosted.advertisesAccountRaven,
                     supportsPrivacy: hosted.advertisesAccountRavenPrivacy, identitySupport: hosted.accountRavenIdentityCapability)
    }

    func body(content: Content) -> some View {
        content.environment(controller)
            .onChange(of: input, initial: true) { _, current in
                guard input == current else { return }
                controller.setRavenVisibilityEnabled(current.ravenVisibilityEnabled)
                let identity = connection.ravenIdentity
                identity.setForeground(current.ravenVisibilityEnabled && NSApplication.shared.isActive)
                let client = current.advertised ? connection.hostedSession?.accountRavenClient { [weak identity] version in
                    Task { @MainActor in identity?.note(version: version, scope: current.scope, grantID: current.generation) }
                } : nil
                identity.bind(scope: current.scope, grantID: current.generation, support: current.identitySupport,
                              client: current.ravenVisibilityEnabled ? client : nil)
                controller.bind(scope: current.scope, grantID: current.generation, client: client)
            }
            .onAppear { connection.ravenIdentity.setForeground(ravenVisibilityEnabled && NSApplication.shared.isActive) }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                connection.ravenIdentity.setForeground(ravenVisibilityEnabled)
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                connection.ravenIdentity.setForeground(false)
            }
    }
}
