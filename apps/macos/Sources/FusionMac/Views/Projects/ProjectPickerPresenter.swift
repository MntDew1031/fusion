import SwiftUI
import UniformTypeIdentifiers

/// Keep picker callback identity separate from its presentation Boolean.
struct ProjectPickerPresenter: View {
    @Bindable var projects: ProjectWindowStore

    var body: some View {
        let request = projects.requestID
        Color.clear
            .frame(width: 0, height: 0)
            .fileImporter(isPresented: $projects.isChoosingFolder, allowedContentTypes: [.folder],
                allowsMultipleSelection: false, onCompletion: { result in
                    if let request { projects.userPickerCompleted(result, request: request) }
                }, onCancellation: {
                    if let request { projects.pickerCancelled(request: request) }
                })
            .fileDialogMessage(projects.isChatAgentFolderConsent
                ? "Choose this chat’s Project folder. Fusion will ask before saving agent access."
                : "Opening a Project lets this workspace and its chats read and work in the folder. Fusion saves access on this Mac until you remove it in Settings.")
            .sheet(isPresented: $projects.isShowingConsent) {
                ProjectConsentView(projects: projects)
                    // Only explicit Cancel/Open actions resolve this transaction.
                    // Passive dismissal must not race an affirmative button.
                    .interactiveDismissDisabled()
            }
    }
}

private struct ProjectConsentView: View {
    @Bindable var projects: ProjectWindowStore

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label("Open a Project", systemImage: "folder.badge.checkmark")
                .font(.title2.weight(.semibold))
            if let url = projects.consentURL {
                Text(url.lastPathComponent).font(.headline)
                Text(url.path).font(.caption).foregroundStyle(Spectrum.secondary)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            Text(projects.isChatAgentFolderConsent
                 ? "Open Project lets this chat’s agent read and edit files in the folder and request project commands or Docker actions. Your approval mode controls review. Relevant contents may be sent to your selected model, including a remote provider."
                 : "Fusion uses this folder for the Explorer and editor. Opening it also lets agents in its chats list, search, read, and work in the folder. Your approval mode controls review of edits, commands, and network requests.")
                .fixedSize(horizontal: false, vertical: true)
            Toggle("Remember this project", isOn: $projects.rememberAccess)
            Text(projects.rememberAccess
                 ? "Save this project approval on this Mac so Fusion can restore the Explorer and editor when you return to its chats. Forget Access removes the saved permission, not your files."
                 : "Use this folder for this window session only. Nothing is added to saved projects; your original files stay where they are.")
                .font(.caption).foregroundStyle(Spectrum.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack {
                Spacer()
                Button("Cancel") { projects.cancelConsent() }.keyboardShortcut(.cancelAction)
                Button("Open Project") { projects.confirmConsent() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 440)
    }
}
