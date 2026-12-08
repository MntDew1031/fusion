import SwiftUI

/// App-wide project status never replaces or disables the chat workspace.
struct ProjectProfileRecoveryBanner: View {
    let services: NativeProjectServices
    let workspace: WorkspaceStore

    private var projects: ProjectWindowStore? { workspace.projects }

    private var presentation: ProjectProfileRecoveryPresentation.Banner {
        ProjectProfileRecoveryPresentation.banner(state: services.recoveryState,
            hasConflict: services.hasProfileConflict, windowID: projects?.windowID)
    }

    var body: some View {
        switch presentation {
        case .none:
            EmptyView()
        case .conflict:
            status(title: "Saved project profile changed", symbol: "exclamationmark.triangle",
                   detail: "Review recovery to close local folders across all windows and reload the saved profile.",
                   color: Spectrum.warning, dismissible: true) {
                Button("Review Recovery…") {
                    workspace.requestProfileRecovery(using: services)
                }
                .disabled(!ProjectProfileRecoveryPresentation.canRequest(
                    state: services.recoveryState, windowPhase: projects?.phase,
                    hasPendingDialog: workspace.hasPendingConfirmation))
                .help("Saved project profile changed. Review recovery to close local folders across all windows and reload the saved profile. \(ProjectProfileRecoveryPresentation.actionTitle)")
                .accessibilityHint("Saved project profile changed. Review recovery to close local folders across all windows and reload the saved profile.")
            }
        case .awaitingConfirmation(let isOwner):
            status(title: "Recovery awaiting confirmation", symbol: "questionmark.circle",
                   detail: isOwner ? "Review the confirmation before local folders are closed."
                       : "Another Fusion window is reviewing recovery. Local folders have not been closed.",
                   color: Spectrum.info) { EmptyView() }
        case .recovering:
            status(title: "Reloading local project profile…", symbol: "folder.badge.gearshape",
                   detail: "Waiting for folder operations to finish. Chat drafts and pane layouts are kept.",
                   color: Spectrum.info) {
                ProgressView().controlSize(.small).accessibilityLabel("Project profile recovery in progress")
            }
        case .failed(let retryID, let message):
            status(title: "Project profile recovery paused", symbol: "exclamationmark.triangle",
                   detail: message + " Local folder browsing stays paused. You can keep working on chat drafts, retry, or quit Fusion.",
                   color: Spectrum.warning, dismissible: true) {
                Button("Retry Reload") { services.retryProfileRecovery(retryID) }
                    .help(message + " Local folder browsing stays paused. Retry reading the saved profile; this does not reopen folders.")
                    .accessibilityHint(message + " Local folder browsing stays paused.")
            }
        }
    }

    private func status<Actions: View>(title: String, symbol: String, detail: String,
                                       color: Color, dismissible: Bool = false,
                                       @ViewBuilder actions: () -> Actions) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol).foregroundStyle(color).accessibilityHidden(true)
            if dismissible {
                NativeDismissibleNoticeStrip(identity: "projectRecovery:\(title):\(detail)") {
                    statusCopy(title: title, detail: detail, color: color)
                }
            } else {
                statusCopy(title: title, detail: detail, color: color)
            }
            Spacer(minLength: 8)
            actions()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Spectrum.raised)
        .overlay(alignment: .bottom) { Rectangle().fill(Spectrum.edge).frame(height: 1) }
        .accessibilityElement(children: .contain)
    }

    private func statusCopy(title: String, detail: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.callout.weight(.semibold)).foregroundStyle(color)
            Text(detail).font(.caption).foregroundStyle(Spectrum.body)
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
    }
}
