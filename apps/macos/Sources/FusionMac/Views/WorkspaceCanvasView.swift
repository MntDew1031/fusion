import SwiftUI

/// Two bounded regions; hidden work tabs remain native window attachments.
struct WorkspaceCanvasView: View {
    @Bindable var workspace: WorkspaceStore
    let localWorker: NativeLocalWorkerTaskCoordinator?
    let galaxy: WorkspaceGalaxyContent?
    @SceneStorage("fusion.workPanel.preferredWidth") private var preferredPanelWidth = 0.0

    init(workspace: WorkspaceStore, localWorker: NativeLocalWorkerTaskCoordinator? = nil,
         galaxy: WorkspaceGalaxyContent? = nil) {
        self.workspace = workspace
        self.localWorker = localWorker
        self.galaxy = galaxy
    }

    var body: some View {
        Group {
#if DEBUG && !FUSION_RELEASE_BUILD
            if ProcessInfo.processInfo.environment["FUSION_LEGACY_PARALLEL_PANES"] == "1" {
                if workspace.destination == .memory, let galaxy {
                    galaxy.makeView().id(galaxy.id)
                } else {
                    LegacyParallelPaneScrollView(workspace: workspace, localWorker: localWorker)
                }
            } else {
                NativePaneScrollView(workspace: workspace, localWorker: localWorker, preferredPanelWidth: $preferredPanelWidth, galaxy: galaxy)
            }
#else
            NativePaneScrollView(workspace: workspace, localWorker: localWorker, preferredPanelWidth: $preferredPanelWidth, galaxy: galaxy)
#endif
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }
}
