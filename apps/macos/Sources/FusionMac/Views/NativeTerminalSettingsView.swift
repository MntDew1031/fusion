import SwiftUI
import FusionCore

struct NativeTerminalSettingsView: View {
    @State private var settings = NativeTerminalShellSettings.shared

    var body: some View {
        Form {
            NativeSettingSection("Shell setup", .shellSetup) {
                Picker("Shell setup", selection: Binding(
                    get: { settings.choice }, set: { settings.choose($0) }
                )) {
                    ForEach(NativeTerminalShellSetup.allCases, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                .accessibilityIdentifier("terminal.settings.shellSetup")
                Text("Applies to new terminals you open. Existing terminals keep their mode. Agent tools and reviewed commands use isolated environments.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("Use my shell setup?", isPresented: Binding(
            get: { settings.needsConfirmation },
            set: { if !$0 { settings.cancelUserSetup() } }
        )) {
            Button("Use My Shell Setup") { settings.confirmUserSetup() }
            Button("Cancel", role: .cancel) { settings.cancelUserSetup() }
        } message: {
            Text("Your shell’s startup files and SSH agent will be available in terminals you open.")
        }
    }
}
