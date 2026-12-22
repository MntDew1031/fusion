#if DEBUG && !FUSION_RELEASE_BUILD
import AppKit
import SwiftUI

/// Own only the scrolling boundary. Disabling automatic content insets prevents
/// SwiftUI's horizontal scroll view from expanding under the native sidebar and
/// toolbar; pane content and splitters remain SwiftUI/native controls.
struct LegacyParallelPaneScrollView: NSViewRepresentable {
    let workspace: WorkspaceStore
    let localWorker: NativeLocalWorkerTaskCoordinator?

    func makeNSView(context: Context) -> PaneScrollContainer {
        PaneScrollContainer(workspace: workspace, localWorker: localWorker)
    }

    func updateNSView(_ view: PaneScrollContainer, context: Context) {
        view.configure(workspace: workspace, localWorker: localWorker)
    }

    final class PaneScrollContainer: NSView {
        private let scrollView = NSScrollView()
        private let document: NSHostingView<PaneDocumentView>
        private var workspace: WorkspaceStore
        private var localWorker: NativeLocalWorkerTaskCoordinator?
        private var paneCount: Int
        private var documentSize = CGSize.zero
        private var isLayingOut = false

        override var isFlipped: Bool { true }

        init(workspace: WorkspaceStore, localWorker: NativeLocalWorkerTaskCoordinator?) {
            self.workspace = workspace
            self.localWorker = localWorker
            paneCount = workspace.layout.panes.count
            document = NSHostingView(rootView: PaneDocumentView(workspace: workspace, size: CGSize(width: 1, height: 1), localWorker: localWorker))
            super.init(frame: .zero)
            document.sizingOptions = []
            scrollView.borderType = .noBorder
            scrollView.drawsBackground = false
            scrollView.automaticallyAdjustsContentInsets = false
            scrollView.contentInsets = .init()
            scrollView.hasVerticalScroller = false
            scrollView.horizontalScrollElasticity = .none
            scrollView.verticalScrollElasticity = .none
            scrollView.documentView = document
            addSubview(scrollView)
            wantsLayer = true
            layer?.masksToBounds = true
        }

        required init?(coder: NSCoder) { nil }

        func configure(workspace: WorkspaceStore, localWorker: NativeLocalWorkerTaskCoordinator?) {
            let changedOwner = self.workspace !== workspace
            let changedWorker = self.localWorker !== localWorker
            let nextCount = workspace.layout.panes.count
            guard changedOwner || changedWorker || nextCount != paneCount else { return }
            self.workspace = workspace
            self.localWorker = localWorker
            paneCount = nextCount
            if changedOwner { documentSize = .zero }
            needsLayout = true
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            needsLayout = true
        }

        override func setFrameSize(_ newSize: NSSize) {
            guard newSize != frame.size else { return }
            super.setFrameSize(newSize)
            needsLayout = true
        }

        override func layout() {
            super.layout()
            guard !isLayingOut else { return }
            isLayingOut = true
            defer { isLayingOut = false }

            // This rectangle comes from the fixed parent allocation and native
            // window content area, never from the document's intrinsic size.
            let safeAllocation = bounds.intersection(safeAreaRect)
            let usable = window.map { safeAllocation.intersection(convert($0.contentLayoutRect, from: nil)) } ?? safeAllocation
            guard !usable.isNull, usable.width > 0, usable.height > 0 else { return }
            let canvasWidth = max(usable.width, CGFloat(workspace.layout.panes.count * 280 + workspace.layout.panes.count - 1))
            let style = NSScroller.preferredScrollerStyle
            let horizontal = canvasWidth > usable.width + 0.5
            let needsTile = scrollView.frame != usable || scrollView.scrollerStyle != style ||
                scrollView.hasHorizontalScroller != horizontal
            if scrollView.frame != usable { scrollView.frame = usable }
            if scrollView.scrollerStyle != style { scrollView.scrollerStyle = style }
            if scrollView.hasHorizontalScroller != horizontal { scrollView.hasHorizontalScroller = horizontal }
            if needsTile { scrollView.tile() }

            // AppKit subtracts its actual non-overlay scrollbar here. The outer
            // viewport is fixed first, so this cannot feed content growth back.
            let nextSize = CGSize(width: canvasWidth, height: max(1, scrollView.contentSize.height))
            if nextSize != documentSize {
                documentSize = nextSize
                document.frame = CGRect(origin: .zero, size: nextSize)
                document.rootView = PaneDocumentView(workspace: workspace, size: nextSize, localWorker: localWorker)
            }
            // AppKit lays out the hosted child in its normal layout traversal.
            // Recursively flushing SwiftUI here can invalidate ancestor sizing
            // while the parent's layout pass is still active.
        }
    }
}

#endif
