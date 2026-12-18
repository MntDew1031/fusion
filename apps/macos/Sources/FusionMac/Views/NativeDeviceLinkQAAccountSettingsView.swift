#if FUSION_QA_DEVICE_LINK
import SwiftUI

struct NativeAccountSettingsView: View {
    @Environment(NativeConnectionStore.self) private var connection
    @Environment(NativeDeviceLinkHost.self) private var linkedPhones: NativeDeviceLinkHost?
    @Environment(NativeRavenController.self) private var ravenController: NativeRavenController?
    @Environment(NativeSettingsWorkspaceRouter.self) private var workspaceRouter: NativeSettingsWorkspaceRouter?

    var body: some View {
        Form {
            Section("Device-link QA account") {
                if connection.connected != nil {
                    Label("Signed in to the loopback fixture", systemImage: "checkmark.shield")
                } else if connection.isBusy {
                    ProgressView("Signing in to the loopback fixture…")
                } else {
                    Button("Sign in to the loopback fixture") { connection.startDeviceLinkQASignIn() }
                }
                if let notice = connection.notice {
                    Text(notice).foregroundStyle(Spectrum.secondary)
                }
            }
            if let linkedPhones {
                NativeLinkedPhonesSettingsView(
                    host: linkedPhones,
                    canOpenFolder: workspaceRouter?.canManageFolderAccess == true,
                    onOpenFolder: { _ = workspaceRouter?.openProject() }
                )
            }
            if let ravenController {
                NativeLinkedAgentsSettingsView(
                    controller: ravenController,
                    canLinkRaven: connection.hostedSession?.advertisesDeviceLinkRaven == true
                )
            }
        }
        .formStyle(.grouped)
        .task { connection.startSessionRenewal() }
    }
}
#endif
