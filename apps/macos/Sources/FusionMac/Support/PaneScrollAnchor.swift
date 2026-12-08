import AppKit
import SwiftUI

/// HSplitView hosts its panes across AppKit boundaries, so ScrollViewReader
/// cannot reliably resolve child ids. This noninteractive anchor reveals the
/// actual pane rectangle in its enclosing horizontal scroll view after layout.
struct PaneScrollAnchor: NSViewRepresentable {
    let requestID: UUID?
    let onReady: () -> Void

    func makeNSView(context: Context) -> RevealAnchorView { RevealAnchorView() }

    func updateNSView(_ view: RevealAnchorView, context: Context) {
        view.requestReveal(requestID, onReady: onReady)
    }

    final class RevealAnchorView: NSView {
        private var requestID: UUID?
        private var onReady: (() -> Void)?
        private var needsReveal = false
        private var isScheduled = false

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func requestReveal(_ id: UUID?, onReady: @escaping () -> Void) {
            self.onReady = onReady
            if id != requestID {
                requestID = id
                needsReveal = id != nil
            }
            scheduleReveal()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            scheduleReveal()
        }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            scheduleReveal()
        }

        private func scheduleReveal() {
            guard needsReveal, !isScheduled, window != nil else { return }
            isScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isScheduled = false
                self.revealPane()
            }
        }

        private func revealPane() {
            guard needsReveal, requestID != nil, let window else { return }
            window.contentView?.layoutSubtreeIfNeeded()
            guard bounds.width > 0 else { return }
            var ancestor = superview
            while let view = ancestor {
                if let scrollView = view as? NSScrollView, !scrollView.hasVerticalScroller {
                    let clip = scrollView.contentView
                    let rectangle = clip.convert(bounds, from: self)
                    let visible = clip.bounds
                    let proposed = PaneScrollGeometry.proposedViewport(
                        revealing: rectangle, from: visible, unobscuredViewport: clip.safeAreaRect
                    )
                    if abs(proposed.origin.x - visible.origin.x) > 0.5 {
                        let constrained = clip.constrainBoundsRect(proposed)
                        // Unified toolbars/sidebars can create negative clip
                        // origins. Preserve them and never scroll vertically.
                        clip.scroll(to: NSPoint(x: constrained.origin.x, y: visible.origin.y))
                        scrollView.reflectScrolledClipView(clip)
                    }
                    needsReveal = false
                    onReady?()
                    return
                }
                ancestor = view.superview
            }
        }
    }
}
