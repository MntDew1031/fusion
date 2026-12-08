import SwiftUI

/// Only the initiating window presents the app-wide confirmation. Presentation
/// callbacks do not consume its token: Cancel/Confirm are explicit transactions.
struct ProjectProfileRecoveryPresenter: View {
    let services: NativeProjectServices
    let windowID: UUID

    private var confirmation: Binding<NativeProjectServices.ProfileRecoveryConfirmation?> {
        Binding(get: {
            ProjectProfileRecoveryPresentation.confirmation(state: services.recoveryState, windowID: windowID)
        }, set: { _ in })
    }

    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .sheet(item: confirmation) { confirmation in
                ProjectProfileRecoveryConfirmationView(
                    cancel: { services.cancelProfileRecoveryConfirmation(confirmation.id) },
                    confirm: { services.confirmProfileRecovery(confirmation.id) }
                )
                .interactiveDismissDisabled()
            }
    }
}

private struct ProjectProfileRecoveryConfirmationView: View {
    let cancel: () -> Void
    let confirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label("Reload local project profile?", systemImage: "folder.badge.gearshape")
                .font(.title2.weight(.semibold))
            Text("Local folders will close in every Fusion window. Your chats, drafts and pane layouts stay in place.")
            Text("No source files are deleted, and established saved projects are not forgotten. Any folder opening still in progress is cancelled; a newly saved access record from that unfinished opening may be rolled back.")
                .font(.callout).foregroundStyle(Spectrum.secondary)
            Label("You must select folders again afterward. Nothing reopens automatically.", systemImage: "hand.raised")
                .font(.callout)
            Divider()
            HStack {
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button("Close Folders and Reload", action: confirm).keyboardShortcut(.defaultAction)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(24)
        .frame(width: 480)
    }
}
