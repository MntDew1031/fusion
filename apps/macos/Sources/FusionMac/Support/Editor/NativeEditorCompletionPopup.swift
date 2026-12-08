import AppKit

/// Display-only suggestion UI. The retained editor/controller validates the
/// report when accepting a row; this view never receives source or edit ranges.
/// A same-window overlay keeps typing focus in the originating text view.
@MainActor
final class NativeEditorCompletionPopup: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private weak var anchor: NSView?
    private weak var window: NSWindow?
    private var overlay: NSView?
    private var table: SuggestionTable?
    private var labels: [String] = []
    private var accept: ((Int) -> Void)?
    private var didDismiss: (() -> Void)?
    private var monitor: Any?
    private var observers: [NSObjectProtocol] = []

    var isVisible: Bool {
        guard let overlay, let anchor, let window else { return false }
        return overlay.superview === window.contentView && anchor.window === window &&
            !anchor.isHiddenOrHasHiddenAncestor && ownsFocus
    }
    var selectedIndex: Int? {
        guard isVisible, let row = table?.selectedRow, labels.indices.contains(row) else { return nil }
        return row
    }
    private var ownsFocus: Bool {
        guard let anchor, let window, window.isKeyWindow,
              let responder = window.firstResponder as? NSView else { return false }
        return responder === anchor || responder.isDescendant(of: anchor)
    }

    @discardableResult
    func present(labels: [String], truncated: Bool, relativeTo rect: NSRect, in anchorView: NSView,
                 onAccept: @escaping (Int) -> Void, onDismiss: @escaping () -> Void) -> Bool {
        dismiss()
        guard !labels.isEmpty, labels.count <= 256,
              labels.allSatisfy({ $0.utf8.count <= 8 * 1024 }),
              labels.reduce(0, { $0 + $1.utf8.count }) <= 256 * 1024,
              let window = anchorView.window, let content = window.contentView,
              !anchorView.isHiddenOrHasHiddenAncestor,
              rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.width.isFinite, rect.height.isFinite else { return false }
        self.anchor = anchorView; self.window = window
        guard ownsFocus else { self.anchor = nil; self.window = nil; return false }
        let area = content.bounds.insetBy(dx: 8, dy: 8)
        guard area.width >= 120, area.height >= 60 else { self.anchor = nil; self.window = nil; return false }
        self.labels = labels; accept = onAccept; didDismiss = onDismiss

        let width = min(420, area.width)
        let height = min(CGFloat(min(8, labels.count)) * 28 + 30, area.height)
        let caret = anchorView.convert(rect, to: content)
        let belowY = content.isFlipped ? caret.maxY + 3 : caret.minY - height - 3
        let aboveY = content.isFlipped ? caret.minY - height - 3 : caret.maxY + 3
        let preferredY = belowY >= area.minY && belowY + height <= area.maxY ? belowY : aboveY
        let frame = NSRect(x: min(max(caret.minX, area.minX), area.maxX - width),
                           y: min(max(preferredY, area.minY), area.maxY - height), width: width, height: height)
        let panel = NSVisualEffectView(frame: frame)
        panel.identifier = NSUserInterfaceItemIdentifier("FusionCompletionPopup")
        panel.material = .menu; panel.blendingMode = .withinWindow; panel.state = .active
        panel.wantsLayer = true; panel.layer?.cornerRadius = 8; panel.layer?.masksToBounds = true
        panel.setAccessibilityLabel("Code suggestions")

        let scroll = NSScrollView(frame: NSRect(x: 0, y: 28, width: width, height: height - 28))
        scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        scroll.drawsBackground = false; scroll.borderType = .noBorder
        let list = SuggestionTable(frame: scroll.bounds)
        list.identifier = NSUserInterfaceItemIdentifier("FusionCompletionSuggestions")
        list.setAccessibilityLabel("Code suggestions")
        list.headerView = nil; list.rowHeight = 28; list.intercellSpacing = .zero
        list.backgroundColor = .clear; list.style = .plain
        list.allowsEmptySelection = false; list.allowsMultipleSelection = false
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("suggestion"))
        column.width = width - 16; list.addTableColumn(column)
        list.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        list.dataSource = self; list.delegate = self
        list.onClick = { [weak self] row in _ = self?.acceptRow(row) }
        scroll.documentView = list
        panel.addSubview(scroll)
        let footer = NSTextField(labelWithString: "\(labels.count)\(truncated ? "+" : "") suggestions   ↑↓ select   ↵ insert   esc dismiss")
        footer.font = .systemFont(ofSize: 11); footer.textColor = .secondaryLabelColor
        footer.lineBreakMode = .byTruncatingTail
        footer.frame = NSRect(x: 10, y: 6, width: width - 20, height: 16)
        panel.addSubview(footer)
        overlay = panel; table = list
        content.addSubview(panel, positioned: .above, relativeTo: nil)
        list.reloadData(); list.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .scrollWheel]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self else { return event }
                return self.handle(event)
            }
        }
        for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification, NSWindow.didResizeNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.requestDismiss() }
            })
        }
        observers.append(NotificationCenter.default.addObserver(forName: NSWindow.didUpdateNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if let self, !self.isVisible { self.requestDismiss() } }
        })
        return true
    }

    func moveSelection(by delta: Int) {
        guard let row = selectedIndex, let table else { requestDismiss(); return }
        let (sum, overflow) = row.addingReportingOverflow(delta)
        let next = overflow ? (delta > 0 ? labels.count - 1 : 0) : min(max(sum, 0), labels.count - 1)
        table.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
        table.scrollRowToVisible(next)
    }
    @discardableResult
    func acceptSelection() -> Bool {
        guard let row = selectedIndex else { requestDismiss(); return false }
        return acceptRow(row)
    }
    @discardableResult
    private func acceptRow(_ row: Int) -> Bool {
        guard isVisible, labels.indices.contains(row), let callback = accept else { requestDismiss(); return false }
        dismiss() // Release callbacks before entering potentially reentrant editor code.
        callback(row)
        return true
    }
    func dismiss() {
        if let monitor { NSEvent.removeMonitor(monitor) }; monitor = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }; observers.removeAll()
        accept = nil; didDismiss = nil; labels.removeAll()
        table?.onClick = nil; table?.delegate = nil; table?.dataSource = nil
        table = nil; overlay?.removeFromSuperview(); overlay = nil
        anchor = nil; window = nil
    }
    private func requestDismiss() {
        let callback = didDismiss
        dismiss(); callback?()
    }
    /// Exposed internally for native event regression checks, not a global hotkey.
    func handle(_ event: NSEvent) -> NSEvent? {
        guard isVisible, let overlay, let window else { requestDismiss(); return event }
        guard event.window === window else { return event }
        if event.type == .keyDown {
            guard (anchor as? NSTextView)?.hasMarkedText() != true else { requestDismiss(); return event }
            let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
            guard modifiers.isEmpty else { requestDismiss(); return event }
            switch event.keyCode {
            case 125: moveSelection(by: 1); return nil
            case 126: moveSelection(by: -1); return nil
            case 36, 76, 48: _ = acceptSelection(); return nil
            case 53: requestDismiss(); return nil
            default: requestDismiss(); return event
            }
        }
        let point = overlay.convert(event.locationInWindow, from: nil)
        if !overlay.bounds.contains(point) { requestDismiss() }
        return event
    }

    func numberOfRows(in tableView: NSTableView) -> Int { labels.count }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        SuggestionRow()
    }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard labels.indices.contains(row) else { return nil }
        let label = NSTextField(labelWithString: labels[row].replacingOccurrences(of: "\n", with: " "))
        label.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        label.lineBreakMode = .byTruncatingTail; label.toolTip = labels[row]
        label.setAccessibilityLabel(labels[row])
        return label
    }
    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        let view = overlay
        // UI ownership is main-actor based. A last reference released elsewhere
        // still removes only this captured view, never a replacement popup.
        if Thread.isMainThread { MainActor.assumeIsolated { view?.removeFromSuperview() } }
        else { Task { @MainActor in view?.removeFromSuperview() } }
    }
}

/// Keep the selected suggestion legible while keyboard focus stays in the
/// editor. The standard table emphasis otherwise follows first-responder state.
@MainActor
private final class SuggestionRow: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        guard isSelected, selectionHighlightStyle != .none else { return }
        NSColor.unemphasizedSelectedContentBackgroundColor.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 3, dy: 2), xRadius: 4, yRadius: 4).fill()
    }
}

@MainActor
private final class SuggestionTable: NSTableView {
    var onClick: ((Int) -> Void)?
    override var acceptsFirstResponder: Bool { false }
    override func mouseDown(with event: NSEvent) {
        guard event.type == .leftMouseDown, event.window === window else { return }
        let row = row(at: convert(event.locationInWindow, from: nil))
        if row >= 0 { onClick?(row) }
    }
}
