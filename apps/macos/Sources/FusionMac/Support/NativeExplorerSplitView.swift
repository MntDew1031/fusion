import AppKit
import SwiftUI

/// The split owns its divider width; hosted SwiftUI content never writes an
/// incidental layout measurement into the saved Explorer preference.
struct NativeExplorerSplitView: NSViewRepresentable {
    let workspace: WorkspaceStore
    let paneID: UUID
    @Binding var preferredWidth: Double
    let onFileAction: (NativeProjectFileActionsSheet.Presentation) -> Void
    @Environment(\.workspacePaneRole) private var paneRole

    func makeNSView(context: Context) -> Container {
        Container(
            explorer: AnyView(ProjectBrowsingPaneView(workspace: workspace, paneID: paneID, onFileAction: onFileAction)
                .foregroundStyle(Spectrum.text).tint(Spectrum.accent)
                .focusedSceneValue(\.workspaceStore, workspace)),
            editor: AnyView(LocalProjectEditorContent(workspace: workspace, paneID: paneID)
                .foregroundStyle(Spectrum.text).tint(Spectrum.accent)
                .focusedSceneValue(\.workspaceStore, workspace)))
    }

    func updateNSView(_ view: Container, context: Context) {
        view.updatePaneRole(paneRole)
        view.configure(preferredWidth: preferredWidth) {
            self.preferredWidth = $0
        }
    }

    @MainActor final class Container: NSSplitView, NSSplitViewDelegate {
        private let explorerHost: NSHostingView<AnyView>
        private let editorHost: NSHostingView<AnyView>
        private let explorerContent: AnyView
        private let editorContent: AnyView
        private var paneRole: WorkspacePaneRole?
        private var preferredWidth = 0.0
        private var lastBoundWidth = Double.nan
        private var widthChanged: (Double) -> Void = { _ in }
        private var isApplyingLayout = false

        init(explorer: AnyView, editor: AnyView) {
            explorerContent = explorer
            editorContent = editor
            explorerHost = NSHostingView(rootView: explorer)
            editorHost = NSHostingView(rootView: editor)
            super.init(frame: .zero)
            isVertical = true
            dividerStyle = .thin
            explorerHost.sizingOptions = []
            editorHost.sizingOptions = []
            addArrangedSubview(explorerHost)
            addArrangedSubview(editorHost)
            delegate = self
        }

        required init?(coder: NSCoder) { nil }

        override var dividerColor: NSColor { NSColor(Spectrum.separator) }

        func updatePaneRole(_ role: WorkspacePaneRole) {
            guard paneRole != role else { return }
            paneRole = role
            explorerHost.rootView = AnyView(explorerContent.environment(\.workspacePaneRole, role))
            editorHost.rootView = AnyView(editorContent.environment(\.workspacePaneRole, role))
        }

        func configure(preferredWidth: Double, widthChanged: @escaping (Double) -> Void) {
            self.widthChanged = widthChanged
            if preferredWidth != lastBoundWidth {
                lastBoundWidth = preferredWidth
                self.preferredWidth = preferredWidth
                needsLayout = true
            }
        }

        override func setFrameSize(_ newSize: NSSize) {
            guard newSize != frame.size else { return }
            let wasApplying = isApplyingLayout
            isApplyingLayout = true
            defer { isApplyingLayout = wasApplying }
            super.setFrameSize(newSize)
            needsLayout = true
        }

        override func layout() {
            let wasApplying = isApplyingLayout
            isApplyingLayout = true
            defer { isApplyingLayout = wasApplying }
            super.layout()
            if bounds.width >= NativeIDELayout.minimumExplorerWidth + NativeIDELayout.minimumEditorWidth + dividerThickness {
                let target = NativeIDELayout(availableWidth: bounds.width,
                                             preferredExplorerWidth: preferredWidth).explorerWidth
                if abs(explorerHost.frame.width - target) > 0.5 {
                    setPosition(target, ofDividerAt: 0)
                }
            }
        }

        func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat,
                       ofSubviewAt dividerIndex: Int) -> CGFloat {
            NativeIDELayout.minimumExplorerWidth
        }

        func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat,
                       ofSubviewAt dividerIndex: Int) -> CGFloat {
            NativeIDELayout(availableWidth: bounds.width, preferredExplorerWidth: preferredWidth).maximumExplorerWidth
        }

        func splitViewDidResizeSubviews(_ notification: Notification) {
            guard !isApplyingLayout, bounds.width > 0 else { return }
            let width = Double(explorerHost.frame.width)
            guard width.isFinite, abs(width - preferredWidth) > 0.5 else { return }
            preferredWidth = width
            DispatchQueue.main.async { [weak self] in
                guard let self, abs(self.preferredWidth - width) <= 0.5 else { return }
                self.widthChanged(width)
            }
        }

        var explorerWidthForTesting: CGFloat { explorerHost.frame.width }
    }
}
