import SwiftUI

/// No WorkspaceStore or native pane exists while a scene identity is unresolved.
struct WorkspaceSceneBootstrap: View {
    @Binding var sceneID: UUID?
    let presentations: WorkspacePresentationCoordinator
    @State private var workspace: WorkspaceStore?
#if FUSION_VISUAL_QA_PROFILE
    @State private var visualQARavenController = NativeRavenController.preview(showRaven: false)
#endif

    var body: some View {
        Group {
            if let workspace {
#if FUSION_VISUAL_QA_PROFILE
                WorkspaceRootView(workspace: workspace, memoryVaults: Native78AVisualEvidence.memoryBookmarks)
                    .environment(visualQARavenController)
                    .modifier(Native78AVisualEvidence(workspace: workspace))
                    .modifier(Native78WVisualEvidence(workspace: workspace, controller: visualQARavenController))
#else
                WorkspaceRootView(workspace: workspace)
#endif
            } else {
                ProgressView("Opening workspace…")
                    .frame(minWidth: 760, minHeight: 540)
                    .task {
                        guard workspace == nil, !Task.isCancelled else { return }
                        let session = presentations.claim(sceneID: sceneID)
                        sceneID = session.sceneID
#if FUSION_CHATSTORE_69E_QA_PROFILE
                        workspace = WorkspaceStore(agentApprovalSettings: .shared, chatApprovalPreferences: .shared,
                            terminals: NativeQAProfile.chatstoreTerminal(), presentationSession: session)
#else
                        workspace = WorkspaceStore(agentApprovalSettings: .shared, chatApprovalPreferences: .shared,
                            presentationSession: session)
#endif
                    }
            }
        }
    }
}
