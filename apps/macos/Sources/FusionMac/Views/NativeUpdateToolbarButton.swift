import SwiftUI

struct NativeUpdateProblemLabel: View {
    let problem: NativeUpdateProblem

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: problem.message)
                .accessibilityIdentifier("fusion.update.problem")
            if let url = problem.downloadURL { downloadLink(to: url) }
        }
        .font(.callout)
    }

    @ViewBuilder private func downloadLink(to url: URL) -> some View {
        let link = Link(destination: url) {
            Text(problem.downloadTitle)
                .underline()
                .foregroundStyle(Color.accentColor)
        }
        .buttonStyle(.link)
        .accessibilityIdentifier("fusion.update.download")
        if #available(macOS 15.0, *) {
            link.pointerStyle(.link)
        } else {
            link.background(UpdateDownloadCursor())
        }
    }
}

private struct UpdateDownloadCursor: NSViewRepresentable {
    func makeNSView(context: Context) -> CursorView { CursorView() }
    func updateNSView(_ view: CursorView, context: Context) {}

    final class CursorView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .pointingHand)
        }
    }
}

struct NativeUpdateToolbarButton: View {
    let updates: NativeUpdateController
    let ready: NativeUpdateReadyPresentation
    let dismiss: () -> Void
    @State private var showingUpdate = false

    var body: some View {
        Button {
            showingUpdate.toggle()
        } label: {
            Image(systemName: "arrow.up")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(Spectrum.wordmarkAccent, in: Circle())
                .frame(width: Spectrum.Metric.railControl, height: Spectrum.Metric.railControl)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(ready.accessibilityLabel)
        .accessibilityIdentifier("fusion.update.ready")
        .help(ready.accessibilityLabel)
        .popover(isPresented: $showingUpdate, arrowEdge: .leading) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top) {
                    Text(ready.title).font(.headline)
                    Spacer(minLength: 4)
                    Button {
                        showingUpdate = false
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss")
                }
                if !ready.notes.isEmpty {
                    Text(verbatim: ready.notes)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .accessibilityIdentifier("fusion.update.notes")
                }
                if let status = updates.status {
                    Text(status)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("fusion.update.restartStatus")
                }
                Button("Restart to update") { updates.restartToUpdate() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!updates.canRestartToUpdate)
                    .accessibilityIdentifier("fusion.update.restart")
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .padding(14)
            .frame(width: 280)
        }
    }
}
