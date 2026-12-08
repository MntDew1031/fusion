import SwiftUI

/// The window is the only presenter. Passive sheet binding writes never consume
/// consent; both buttons capture the exact request that the user actually saw.
struct ProjectFilePreviewPresenter: View {
    let preview: ProjectFilePreviewStore

    private var pendingConsent: Binding<ProjectFilePreviewStore.Consent?> {
        Binding(get: { preview.hasPendingConsent ? preview.consent : nil }, set: { _ in })
    }

    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .sheet(item: pendingConsent) { consent in
                VStack(alignment: .leading, spacing: 18) {
                    Label(consent.opensInEditor ? "Open this file in the editor?" : "Read this file?", systemImage: "doc.text.magnifyingglass")
                        .font(.title2.weight(.semibold))
                    Text(consent.displayName).font(.headline).lineLimit(2).textSelection(.enabled)
                    ScrollView {
                        Text("\(consent.selection.displayName) / \(consent.displayPath)")
                            .font(.caption).foregroundStyle(Spectrum.secondary)
                            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }.frame(maxHeight: 96)
                    Text(consent.opensInEditor ? ProjectFilePreviewPresentation.editorConsentMessage : ProjectFilePreviewPresentation.consentMessage)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("This permission is for this read only. Nothing is added to saved access.")
                        .font(.caption).foregroundStyle(Spectrum.secondary)
                    Divider()
                    HStack {
                        Spacer()
                        Button("Cancel") { preview.cancelConsent(id: consent.id) }
                            .keyboardShortcut(.cancelAction)
                        Button(consent.opensInEditor ? "Read and Open" : "Read File") { preview.confirmConsent(id: consent.id) }
                            .keyboardShortcut(.defaultAction)
                    }
                }
                .padding(24).frame(width: 460)
                .interactiveDismissDisabled()
            }
    }
}

enum ProjectFilePreviewPresentation {
    static let editorConsentMessage = "Fusion will read this file once and open its checked contents in the editor on this Mac, up to 1 MiB. Editing stays in memory until you choose Save and grant fresh folder access. Nothing is uploaded or shared with an AI agent."

    static let consentMessage = "Fusion will read this file's contents once and show a read-only preview on this Mac, up to 1 MiB. It will not edit or save the file, upload its contents, or give an AI agent access."

    static func showsSurface(state: ProjectFilePreviewStore.State, ownerPaneID: UUID?, paneID: UUID) -> Bool {
        guard ownerPaneID == paneID else { return false }
        switch state {
        case .reading, .cancelling, .preview, .failed: return true
        case .idle, .awaitingConsent, .closed: return false
        }
    }
}
