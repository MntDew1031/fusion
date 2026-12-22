import FusionCore
import SwiftUI

struct NativeAccountRavenAppHookup: ViewModifier {
    let controller: NativeAccountRavenController
    let connection: NativeConnectionStore

    private struct SessionInput: Equatable {
        let scope: NativeCredentialKey?
        let generation: UUID?
        let advertised: Bool
        let supportsPrivacy: Bool
    }

    private var input: SessionInput {
        let scope = connection.connected?.credentialKey
        guard let hosted = connection.hostedSession, hosted.credentialKey == scope else {
            return .init(scope: scope, generation: nil, advertised: false, supportsPrivacy: false)
        }
        return .init(scope: scope, generation: hosted.accountRavenGrantID,
                     advertised: hosted.advertisesAccountRaven,
                     supportsPrivacy: hosted.advertisesAccountRavenPrivacy)
    }

    func body(content: Content) -> some View {
        content.environment(controller)
            .onChange(of: input, initial: true) { _, current in
                guard input == current else { return }
                let client = current.advertised ? connection.hostedSession?.accountRavenClient() : nil
                controller.bind(scope: current.scope, grantID: current.generation, client: client)
            }
    }
}
