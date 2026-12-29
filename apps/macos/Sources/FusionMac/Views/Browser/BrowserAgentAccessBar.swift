import SwiftUI

/// One line of controls while a chat agent owns this browser tab.
struct BrowserAgentAccessBar: View {
    @Environment(\.workspacePaneRole) private var paneRole: WorkspacePaneRole
    let isWorking: Bool
    let isUserInControl: Bool
    let onStop: () -> Void
    let onTakeOver: () -> Void
    let onHandBack: () -> Void

    var body: some View {
        if isWorking || isUserInControl {
            HStack(spacing: 8) {
                Text(isUserInControl ? "You have control" : "Agent is using the browser")
                    .font(.caption)
                    .foregroundStyle(Spectrum.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.9)
                Spacer(minLength: 4)
                Button(isUserInControl ? "Hand back" : "Take over",
                       action: isUserInControl ? onHandBack : onTakeOver)
                    .help(isUserInControl ? "Resume agent actions on this tab." :
                          "Pause agent actions and take control of this tab.")
                Button("Stop", role: .destructive, action: onStop)
                    .help("Stop further agent actions on this tab. Actions already sent are not undone.")
                    .accessibilityHint("Stops further agent actions on this tab.")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(paneRole.background)
            .overlay(alignment: .bottom) { Divider() }
            .accessibilityElement(children: .contain)
        }
    }
}
