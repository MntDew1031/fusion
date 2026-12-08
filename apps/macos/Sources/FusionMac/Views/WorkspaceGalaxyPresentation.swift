import SwiftUI

/// The same host presents Galaxy as either a full destination or a work tab.
struct WorkspaceGalaxyContent {
    let id: String
    let makeView: @MainActor () -> AnyView
}

@MainActor @Observable
final class WorkspaceGalaxyPresentation {
    private var content: WorkspaceGalaxyContent?
    private var isVisible = false

    var visibleContent: WorkspaceGalaxyContent? { isVisible ? content : nil }

    func setContent(_ next: WorkspaceGalaxyContent?) {
        if content?.id != next?.id { content = next }
    }

    func setVisible(_ visible: Bool) {
        if isVisible != visible { isVisible = visible }
    }
}

struct WorkspaceGalaxyHost: View {
    let presentation: WorkspaceGalaxyPresentation

    var body: some View {
        if let content = presentation.visibleContent {
            content.makeView()
                .id(content.id)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
