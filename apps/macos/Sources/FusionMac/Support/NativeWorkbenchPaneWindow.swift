import AppKit
import FusionCore

/// Receives an existing retained pane host. Closing the presentation redocks it
/// through the owner, so the parent workspace still owns all shutdown work.
@MainActor final class NativeWorkbenchPaneWindow: NSPanel, NSWindowDelegate {
    private(set) weak var owningWorkspaceWindow: NSWindow?
    var requestRedock: (() -> Void)?
    var frameChanged: ((WorkspacePaneFrame) -> Void)?
    var focused: (() -> Void)?

    init?(frame: WorkspacePaneFrame, parent: NSWindow, visibleScreens: [NSRect]) {
        let requested = NSRect(x: frame.x, y: frame.y, width: frame.width, height: frame.height)
        let usable = visibleScreens.filter {
            !$0.isNull && !$0.isInfinite && $0.width >= 360 && $0.height >= 300
        }
        let center = NSPoint(x: requested.midX, y: requested.midY)
        let parentCenter = NSPoint(x: parent.frame.midX, y: parent.frame.midY)
        guard let visible = usable.first(where: { $0.contains(center) }) ??
            usable.first(where: { $0.contains(parentCenter) }) ?? usable.first else { return nil }
        let width = min(visible.width, max(360, requested.width))
        let height = min(visible.height, max(300, requested.height))
        let restored = NSRect(x: min(visible.maxX - width, max(visible.minX, requested.minX)),
                              y: min(visible.maxY - height, max(visible.minY, requested.minY)),
                              width: width, height: height)
        owningWorkspaceWindow = parent
        super.init(contentRect: restored, styleMask: [.titled, .closable, .resizable],
                   backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isFloatingPanel = false
        hidesOnDeactivate = false
        minSize = NSSize(width: 360, height: 300)
        setFrame(restored, display: false)
        delegate = self
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        requestRedock?()
        return false
    }

    func windowDidMove(_ notification: Notification) { recordFrame() }
    func windowDidResize(_ notification: Notification) { recordFrame() }
    func windowDidBecomeKey(_ notification: Notification) { focused?() }

    private func recordFrame() {
        if let saved = WorkspacePaneFrame(x: frame.minX, y: frame.minY,
                                         width: frame.width, height: frame.height) {
            frameChanged?(saved)
        }
    }
}
