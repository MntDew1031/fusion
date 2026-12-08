import SwiftUI

struct NativeBrowserTransferReviewView: View {
    let request: BrowserTransferRequest
    let resolve: (Bool) -> Void
    let revokeAccess: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.lg) {
            Label(request.kind == .download ? "Review browser download" : "Review browser upload",
                  systemImage: request.kind == .download ? "arrow.down.doc" : "arrow.up.doc")
                .font(.headline)
            Text(request.kind == .upload
                 ? "Uploading sends the selected local file to this site. Review this transfer."
                 : "Downloading stages a file from this site. Review this transfer before choosing where to save it.")
            LabeledContent("Site", value: NativeBrowserAuthority.origin(of: request.sourceURL) ?? "Unavailable")
            LabeledContent("File", value: ChatToolDisplayText.sanitized(request.suggestedFilename))
            Text("This decision applies to this attempt only.")
                .foregroundStyle(Spectrum.secondary)
            HStack {
                Button("Revoke Agent Access", action: revokeAccess)
                    .accessibilityLabel("Revoke browser agent access")
                Spacer()
                Button("Deny") { resolve(false) }.keyboardShortcut(.cancelAction)
                Button("Allow") { resolve(true) }
            }
        }
        .padding(Spectrum.Space.xl)
        .frame(width: 500)
        .interactiveDismissDisabled()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Browser file transfer review")
    }
}
