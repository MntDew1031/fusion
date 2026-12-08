import SwiftUI

struct ProjectTreeStatusView: View {
    let phase: ProjectTreeStore.Phase
    let hasRows: Bool
    let load: () -> Void
    let more: () -> Void
    let retry: () -> Void

    var body: some View {
        switch phase {
        case .closed:
            Button("Load folder", action: load).buttonStyle(.link)
        case .loading:
            VStack(alignment: .leading, spacing: 8) {
                Text(hasRows ? "Refreshing…" : "Loading folder…")
                    .font(.caption).foregroundStyle(Spectrum.secondary)
                if !hasRows {
                    ForEach(0..<3, id: \.self) { index in
                        Label(index == 1 ? "Project file name" : "Folder name", systemImage: index == 0 ? "folder" : "doc")
                            .redacted(reason: .placeholder)
                            .accessibilityHidden(true)
                            .frame(height: 22)
                    }
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Loading folder")
            .padding(.vertical, 6)
        case .partial:
            Button("Continue scanning…", systemImage: "ellipsis", action: more)
                .buttonStyle(.link)
                .help("Load the next bounded page. An empty page does not mean this folder is empty.")
        case .empty:
            Text("No visible items").font(.caption).foregroundStyle(Spectrum.secondary)
        case .cancelled:
            HStack {
                Text("Loading cancelled").font(.caption)
                Button("Retry", action: retry).buttonStyle(.link)
            }
            .foregroundStyle(Spectrum.secondary)
        case .unavailable(let error):
            VStack(alignment: .leading, spacing: 5) {
                Label(error.localizedDescription, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(Spectrum.warning)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Retry folder", action: retry).buttonStyle(.link)
            }
            .padding(.vertical, 6)
        case .loaded:
            EmptyView()
        }
    }
}
