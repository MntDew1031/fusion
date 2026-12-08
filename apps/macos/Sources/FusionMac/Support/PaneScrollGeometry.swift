import Foundation

enum PaneScrollGeometry {
    /// Both rectangles must use the clip view's coordinates. Native scroll
    /// limits/insets are applied afterward by NSClipView.constrainBoundsRect.
    static func proposedViewport(
        revealing pane: CGRect,
        from clipBounds: CGRect,
        unobscuredViewport: CGRect? = nil
    ) -> CGRect {
        let visible = unobscuredViewport ?? clipBounds
        var proposed = clipBounds
        if pane.minX < visible.minX {
            proposed.origin.x += pane.minX - visible.minX
        } else if pane.maxX > visible.maxX {
            proposed.origin.x += pane.maxX - visible.maxX
        }
        return proposed
    }
}
