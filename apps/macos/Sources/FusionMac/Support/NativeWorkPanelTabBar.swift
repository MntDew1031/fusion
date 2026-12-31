import AppKit
import FusionCore
import OSLog
import SwiftUI

/// AppKit-owned work-panel chrome. Retained pane roots include WebKit, terminal,
/// and text-system views, so this strip deliberately avoids another SwiftUI
/// responder layer for its primary pointer controls.
@MainActor final class NativeWorkPanelTabBar: NSView {
    static let chromeHeight: CGFloat = Spectrum.Metric.header
    private static let logger = Logger(
        subsystem: "com.obsidian-raven.fusion.mac.app",
        category: "WorkTabs"
    )
    private var workspace: WorkspaceStore
    private var tabButtons: [WorkPanelChromeButton] = []
    private var closeButtons: [WorkPanelChromeButton] = []
    private var tabIDs: [Int: UUID] = [:]
    private var closeIDs: [Int: UUID] = [:]
    private var renderedTabIDs: [UUID] = []
    private var renderedLabels: [String] = []
    private let addButton = WorkPanelChromeButton()
    private let newTabButton = WorkPanelChromeButton()
    private let closeNewTabButton = WorkPanelChromeButton()
    private let galaxyButton = WorkPanelChromeButton()
    private let closeGalaxyButton = WorkPanelChromeButton()
    private let sideChatButton = WorkPanelChromeButton()
    private let closeSideChatButton = WorkPanelChromeButton()
    private let overflowButton = WorkPanelChromeButton()
    private let expandButton = WorkPanelChromeButton()
    private let collapseButton = WorkPanelChromeButton()
    private let overflowMenu = NSMenu()
    private(set) var hiddenTabIDs: [UUID] = []
    private var pointerMonitor: Any?
    private weak var pressedControl: WorkPanelChromeButton?
    private var pressBeganInChrome = false
    private(set) var showsNewTab = false
    private var newTabSelectedPaneID: UUID?
    private var hasGalaxyTab = false
    private(set) var showsGalaxyTab = false
    private var sideChatID: UUID?
    private var sideChatSelectedPaneID: UUID?
    private(set) var showsSideChatTab = false
    var onNewTabChanged: ((Bool) -> Void)?
    var onGalaxyChanged: ((Bool) -> Void)?
    var onSideChatChanged: ((Bool) -> Void)?
    var onExpand: (() -> Void)?
    var onClose: (() -> Void)?

    var testingOverflowMenuPresenter: ((NSMenu) -> Void)?

    override var isFlipped: Bool { true }

    /// The container routes this chrome row ahead of retained WebKit, terminal,
    /// and editor views. Normal AppKit hit testing must then return the actual
    /// button so it owns the complete native press lifecycle.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, bounds.contains(point) else { return nil }
        return control(at: point) ?? self
    }

    init(workspace: WorkspaceStore) {
        self.workspace = workspace
        super.init(frame: .zero)
        clipsToBounds = true
        configureFixedControls()
        update(workspace: workspace)
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        if let pointerMonitor {
            NSEvent.removeMonitor(pointerMonitor)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            removePointerMonitor()
        } else {
            installPointerMonitorIfNeeded()
        }
    }

    func update(workspace: WorkspaceStore) {
        let workspaceChanged = self.workspace !== workspace
        self.workspace = workspace
        if showsNewTab && (workspaceChanged || newTabSelectedPaneID != workspace.layout.workPanel.selectedTabID) {
            setNewTabVisible(false)
        }
        let currentSideChatID = workspace.sideChat?.pane.paneID
        if currentSideChatID != sideChatID {
            sideChatID = currentSideChatID
            setSideChatSelected(currentSideChatID != nil)
        } else if showsSideChatTab && (!workspace.isPanelSideChatPresented ||
            sideChatSelectedPaneID != workspace.layout.workPanel.selectedTabID) {
            setSideChatSelected(false)
        }
        let tabs = workspace.layout.workTabs
        let ids = tabs.map(\.id)
        let labels = tabs.map { workspace.workPanelLabel(for: $0) }
        if workspaceChanged || renderedTabIDs != ids || renderedLabels != labels {
            rebuildTabControls(tabs: tabs, labels: labels)
        } else {
            refreshTabAppearance(tabs: tabs)
        }
        refreshFixedControlState()
        needsLayout = true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(Spectrum.contextPanel).setFill()
        NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: bounds.width,
            height: bounds.height + Spectrum.Radius.panel),
            xRadius: Spectrum.Radius.panel, yRadius: Spectrum.Radius.panel).fill()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
        subviews.forEach { $0.needsDisplay = true }
    }

    override func layout() {
        super.layout()
        let padding = Spectrum.Space.sm
        let controlHeight: CGFloat = 30
        let gap = Spectrum.Space.xs
        let collapseWidth: CGFloat = 30
        let expandWidth: CGFloat = 30
        let overflowWidth: CGFloat = 30
        let addWidth: CGFloat = 30
        let right = bounds.maxX - padding
        collapseButton.frame = NSRect(x: right - collapseWidth, y: 5, width: collapseWidth, height: controlHeight)
        expandButton.frame = NSRect(x: collapseButton.frame.minX - gap - expandWidth, y: 5, width: expandWidth, height: controlHeight)
        addButton.frame = NSRect(x: expandButton.frame.minX - gap - addWidth, y: 5, width: addWidth, height: controlHeight)
        overflowButton.frame = NSRect(x: addButton.frame.minX - gap - overflowWidth, y: 5,
                                      width: overflowWidth, height: controlHeight)

        var x = padding
        let minimumTabWidth: CGFloat = 88
        let accessoryCount = (showsNewTab ? 1 : 0) + (hasGalaxyTab ? 1 : 0) + (sideChatID == nil ? 0 : 1)
        let preferredAccessoryWidth: CGFloat = 132
        let preferredAccessoryRoom = CGFloat(accessoryCount) * preferredAccessoryWidth
            + CGFloat(max(0, accessoryCount - 1)) * gap
        let newTabRoom = min(preferredAccessoryRoom, max(0, overflowButton.frame.minX - gap - padding))
        let allTabsFit = CGFloat(tabButtons.count) * minimumTabWidth
            + CGFloat(max(0, tabButtons.count - 1)) * gap <= addButton.frame.minX - gap - padding - newTabRoom
        overflowButton.isHidden = allTabsFit
        let tabLimit = (allTabsFit ? addButton.frame.minX : overflowButton.frame.minX) - gap
        let maximumTabX = tabLimit - newTabRoom
        let capacity = max(1, Int((maximumTabX - padding + gap) / (minimumTabWidth + gap)))
        let selected = workspace.layout.workPanel.selectedTabID
            .flatMap { renderedTabIDs.firstIndex(of: $0) } ?? 0
        var visible = Set(allTabsFit ? Array(tabButtons.indices) : [selected])
        if accessoryCount > 0 && maximumTabX - padding < minimumTabWidth { visible.removeAll() }
        if !allTabsFit && (accessoryCount == 0 || maximumTabX - padding >= minimumTabWidth) {
            for index in tabButtons.indices where visible.count < capacity { visible.insert(index) }
        }
        hiddenTabIDs = tabButtons.indices.filter { !visible.contains($0) }.compactMap { tabIDs[$0] }
        let sharedWidth = max(0, (maximumTabX - padding - gap * CGFloat(max(0, visible.count - 1))) / CGFloat(max(1, visible.count)))
        for (index, pair) in zip(tabButtons, closeButtons).enumerated() {
            let (tab, close) = pair
            guard visible.contains(index) else { tab.isHidden = true; close.isHidden = true; continue }
            let naturalTitleWidth = (tab.title as NSString).size(withAttributes: [.font: tab.font as Any]).width
            let contentWidth = naturalTitleWidth + (tab.image?.size.width ?? 0) + 6
            let requestedTabWidth = min(200, max(104, ceil(contentWidth) + 48))
            let tabWidth = min(requestedTabWidth, sharedWidth)
            tab.isHidden = false; close.isHidden = false
            tab.frame = NSRect(x: x, y: 5, width: tabWidth, height: controlHeight)
            tab.fitTitle(to: tabWidth)
            // The close control shares the tab's surface, so it is aligned with
            // the label while still retaining its own generous click target.
            close.frame = NSRect(x: tab.frame.maxX - 28, y: 5, width: 28, height: controlHeight)
            x = tab.frame.maxX + gap
        }
        let accessoryWidth = min(preferredAccessoryWidth, max(0, (tabLimit - x - gap * CGFloat(max(0, accessoryCount - 1))) /
            CGFloat(max(1, accessoryCount))))
        for (button, close, shown) in [(galaxyButton, closeGalaxyButton, hasGalaxyTab),
                                        (sideChatButton, closeSideChatButton, sideChatID != nil),
                                        (newTabButton, closeNewTabButton, showsNewTab)] {
            button.isHidden = !shown; close.isHidden = !shown
            guard shown else { continue }
            button.frame = NSRect(x: x, y: 5, width: accessoryWidth, height: controlHeight)
            button.fitTitle(to: accessoryWidth)
            close.frame = NSRect(x: button.frame.maxX - 28, y: 5, width: 28, height: controlHeight)
            x = button.frame.maxX + gap
        }
    }

    func tabFrame(for paneID: UUID) -> NSRect? {
        guard let index = tabIDs.first(where: { $0.value == paneID })?.key,
              tabButtons.indices.contains(index), !tabButtons[index].isHidden else { return nil }
        return tabButtons[index].frame
    }

    var newButtonFrame: NSRect { addButton.frame }
    var overflowButtonFrame: NSRect? { overflowButton.isHidden ? nil : overflowButton.frame }

    private func control(at point: NSPoint) -> WorkPanelChromeButton? {
        for button in closeButtons.reversed() where !button.isHidden && button.frame.contains(point) { return button }
        if !closeNewTabButton.isHidden && closeNewTabButton.frame.contains(point) { return closeNewTabButton }
        if !closeGalaxyButton.isHidden && closeGalaxyButton.frame.contains(point) { return closeGalaxyButton }
        if !closeSideChatButton.isHidden && closeSideChatButton.frame.contains(point) { return closeSideChatButton }
        if !galaxyButton.isHidden && galaxyButton.frame.contains(point) { return galaxyButton }
        if !sideChatButton.isHidden && sideChatButton.frame.contains(point) { return sideChatButton }
        for button in tabButtons.reversed() where !button.isHidden && button.frame.contains(point) { return button }
        if !overflowButton.isHidden && overflowButton.frame.contains(point) { return overflowButton }
        if !newTabButton.isHidden && newTabButton.frame.contains(point) { return newTabButton }
        if !addButton.isHidden && addButton.frame.contains(point) { return addButton }
        if !expandButton.isHidden && expandButton.frame.contains(point) { return expandButton }
        if !collapseButton.isHidden && collapseButton.frame.contains(point) { return collapseButton }
        return nil
    }

    /// Retained WebKit, terminal, and text-system descendants can disrupt the
    /// responder-chain handoff between a native button's mouse-down and
    /// mouse-up. Observe the complete gesture before responder dispatch and
    /// deliver exactly one action only when release lands on the same control.
    /// The NSButtons remain the accessible and keyboard-operable controls.
    private func installPointerMonitorIfNeeded() {
        guard pointerMonitor == nil else { return }
        pointerMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
        ) { [weak self] event in
            self?.handlePointerEvent(event) ?? event
        }
    }

    private func removePointerMonitor() {
        guard let pointerMonitor else { return }
        NSEvent.removeMonitor(pointerMonitor)
        self.pointerMonitor = nil
        cancelTrackedPress()
    }

    /// Internal so focused AppKit tests can drive the same event-monitor path
    /// without entering NSButton's blocking native tracking loop.
    func handlePointerEvent(_ event: NSEvent) -> NSEvent? {
        if event.type == .leftMouseDown {
            cancelTrackedPress()
        }
        guard let window, event.window === window, !isHiddenOrHasHiddenAncestor else {
            if event.type == .leftMouseUp || event.type == .leftMouseDown {
                cancelTrackedPress()
            }
            return event
        }
        let point = convert(event.locationInWindow, from: nil)

        switch event.type {
        case .leftMouseDown:
            guard bounds.contains(point), let control = control(at: point) else { return event }
            if !window.isKeyWindow { window.makeKey() }
            pressBeganInChrome = true
            if control.isEnabled {
                pressedControl = control
                control.highlight(true)
            }
            Self.logger.debug("pointer down role=\(self.role(of: control), privacy: .public) enabled=\(control.isEnabled)")
            return nil

        case .leftMouseDragged:
            guard pressBeganInChrome else { return event }
            if let pressedControl {
                pressedControl.highlight(control(at: point) === pressedControl)
            }
            return nil

        case .leftMouseUp:
            guard pressBeganInChrome else { return event }
            let pressed = pressedControl
            let shouldSend = pressed.map {
                $0.isEnabled && $0.isDescendant(of: self) && control(at: point) === $0
            } ?? false
            let role = pressed.map(role(of:)) ?? "disabled"
            cancelTrackedPress()
            if let pressed, shouldSend {
                let delivered = pressed.sendAction(pressed.action, to: pressed.target)
                Self.logger.debug("pointer action role=\(role, privacy: .public) delivered=\(delivered)")
            } else {
                Self.logger.debug("pointer cancelled role=\(role, privacy: .public)")
            }
            return nil

        default:
            return event
        }
    }

    private func cancelTrackedPress() {
        pressedControl?.highlight(false)
        pressedControl = nil
        pressBeganInChrome = false
    }

    private func role(of control: WorkPanelChromeButton) -> String {
        if control === addButton { return "new" }
        if control === newTabButton { return "new tab" }
        if control === closeNewTabButton { return "close new tab" }
        if control === galaxyButton { return "galaxy tab" }
        if control === closeGalaxyButton { return "close galaxy tab" }
        if control === sideChatButton { return "side chat tab" }
        if control === closeSideChatButton { return "close side chat tab" }
        if control === expandButton { return "expand" }
        if control === overflowButton { return "overflow" }
        if control === collapseButton { return "collapse" }
        if closeButtons.contains(where: { $0 === control }) { return "close" }
        return "tab"
    }

    private func configureFixedControls() {
        addButton.title = ""
        addButton.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "New tab")
        style(addButton)
        addButton.target = self
        addButton.action = #selector(openNewTab)
        addButton.setAccessibilityLabel("New tab")
        addButton.setAccessibilityIdentifier("workspace.workPanelAddMenu")
        addSubview(addButton)

        newTabButton.title = "New Tab"
        newTabButton.image = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)
        newTabButton.imagePosition = .imageLeading
        newTabButton.contentTrailingInset = 28
        style(newTabButton, selected: true)
        newTabButton.target = self
        newTabButton.action = #selector(openNewTab)
        newTabButton.setAccessibilityLabel("New Tab page")
        addSubview(newTabButton)

        closeNewTabButton.title = ""
        closeNewTabButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close New Tab")
        style(closeNewTabButton, embedded: true)
        closeNewTabButton.target = self
        closeNewTabButton.action = #selector(closeNewTab)
        closeNewTabButton.setAccessibilityLabel("Close New Tab page")
        addSubview(closeNewTabButton)

        galaxyButton.title = "Memory"
        galaxyButton.image = NSImage(systemSymbolName: NavigationDestination.memory.symbol, accessibilityDescription: nil)
        galaxyButton.imagePosition = .imageLeading
        galaxyButton.contentTrailingInset = 28
        galaxyButton.target = self
        galaxyButton.action = #selector(openGalaxyTab)
        galaxyButton.setAccessibilityLabel("Memory work tab")
        galaxyButton.toolTip = "Show Memory work tab"
        style(galaxyButton)
        addSubview(galaxyButton)

        closeGalaxyButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)
        closeGalaxyButton.target = self
        closeGalaxyButton.action = #selector(closeGalaxyTab)
        closeGalaxyButton.setAccessibilityLabel("Close Memory work tab")
        style(closeGalaxyButton, embedded: true)
        addSubview(closeGalaxyButton)

        sideChatButton.title = "Side Chat"
        sideChatButton.image = NSImage(systemSymbolName: "rectangle.split.2x1", accessibilityDescription: nil)
        sideChatButton.imagePosition = .imageLeading
        sideChatButton.contentTrailingInset = 28
        sideChatButton.target = self
        sideChatButton.action = #selector(openSideChatTab)
        sideChatButton.setAccessibilityLabel("Side Chat work tab")
        sideChatButton.toolTip = "Show Side Chat work tab"
        style(sideChatButton)
        addSubview(sideChatButton)

        closeSideChatButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)
        closeSideChatButton.target = self
        closeSideChatButton.action = #selector(closeSideChatTab)
        closeSideChatButton.setAccessibilityLabel("Close Side Chat work tab")
        style(closeSideChatButton, embedded: true)
        addSubview(closeSideChatButton)

        overflowButton.title = ""
        overflowButton.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: "More work tabs")
        style(overflowButton)
        overflowButton.target = self
        overflowButton.action = #selector(showOverflowMenu)
        overflowButton.setAccessibilityLabel("More work tabs")
        overflowButton.setAccessibilityIdentifier("workspace.workPanelOverflow")
        addSubview(overflowButton)

        expandButton.title = ""
        expandButton.image = NSImage(systemSymbolName: "arrow.up.left.and.arrow.down.right", accessibilityDescription: "Expand work panel")
        style(expandButton)
        expandButton.target = self
        expandButton.action = #selector(expandWorkPanel)
        expandButton.setAccessibilityLabel("Expand work panel")
        addSubview(expandButton)

        collapseButton.title = ""
        collapseButton.image = NSImage(systemSymbolName: "sidebar.right", accessibilityDescription: "Collapse work panel")
        style(collapseButton)
        collapseButton.target = self
        collapseButton.action = #selector(collapseWorkPanel)
        collapseButton.setAccessibilityLabel("Collapse work panel")
        addSubview(collapseButton)
    }

    private func refreshFixedControlState() {
        let canInteract = workspace.canInteractWithWorkPanel
        addButton.isEnabled = canInteract
        addButton.toolTip = canInteract ? "Open a new work tab" : workspace.workPanelInteractionMessage
        expandButton.isEnabled = canInteract
        expandButton.toolTip = canInteract ? "Expand work panel" : workspace.workPanelInteractionMessage
        newTabButton.isEnabled = canInteract
        closeNewTabButton.isEnabled = canInteract
        galaxyButton.isEnabled = canInteract
        closeGalaxyButton.isEnabled = canInteract
        sideChatButton.isEnabled = canInteract
        closeSideChatButton.isEnabled = canInteract && !workspace.sideChatKeeping
        collapseButton.isEnabled = canInteract && (!workspace.layout.workTabs.isEmpty || showsNewTab || showsGalaxyTab || showsSideChatTab ||
            ConversationSummaryCard.hasContent(workspace: workspace))
        collapseButton.toolTip = canInteract ? "Hide work panel" : workspace.workPanelInteractionMessage
        overflowButton.isEnabled = canInteract
        overflowButton.toolTip = canInteract ? "Show hidden work tabs" : workspace.workPanelInteractionMessage
    }

    private func rebuildTabControls(tabs: [PaneInstance], labels: [String]) {
        cancelTrackedPress()
        tabButtons.forEach { $0.removeFromSuperview() }
        closeButtons.forEach { $0.removeFromSuperview() }
        tabButtons.removeAll(keepingCapacity: true)
        closeButtons.removeAll(keepingCapacity: true)
        tabIDs.removeAll(keepingCapacity: true)
        closeIDs.removeAll(keepingCapacity: true)
        renderedTabIDs = tabs.map(\.id)
        renderedLabels = labels
        hiddenTabIDs = []
        let canInteract = workspace.canInteractWithWorkPanel
        for (index, pane) in tabs.enumerated() {
            let label = labels[index]
            let button = WorkPanelChromeButton(title: label, target: self, action: #selector(selectTab(_:)))
            button.tag = index
            tabIDs[index] = pane.id
            button.image = NSImage(systemSymbolName: pane.kind.symbol, accessibilityDescription: nil)
            button.imagePosition = .imageLeading
            style(button, selected: !showsNewTab && !showsGalaxyTab && !showsSideChatTab && workspace.layout.workPanel.selectedTabID == pane.id)
            button.lineBreakMode = .byTruncatingTail
            // Keep the icon and title as one visually centered group. The close
            // control is overlaid at the trailing edge, so its width is reserved
            // from the title area rather than shifting the visible tab label.
            button.contentTrailingInset = 28
            button.isEnabled = canInteract
            button.toolTip = canInteract ? "Show \(label) work tab" : workspace.workPanelInteractionMessage
            button.setAccessibilityLabel(label)
            configureArrangementMenu(for: button, pane: pane)
            button.setAccessibilityValue(workspace.layout.workPanel.selectedTabID == pane.id ? "Selected work tab" : "Work tab")
            addSubview(button)
            tabButtons.append(button)

            let close = WorkPanelChromeButton(title: "", target: self, action: #selector(closeTab(_:)))
            close.tag = index
            closeIDs[index] = pane.id
            close.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close \(label)")
            style(close, embedded: true)
            close.isEnabled = workspace.canChangeWorkPanelPresentation
            close.toolTip = "Close \(label)"
            close.setAccessibilityLabel("Close \(label) work tab")
            addSubview(close)
            closeButtons.append(close)
        }
    }

    /// A tab switch changes only selected state. Rebuilding controls here would
    /// remove AppKit's currently tracking button between mouse-down and mouse-up.
    private func refreshTabAppearance(tabs: [PaneInstance]) {
        let canInteract = workspace.canInteractWithWorkPanel
        for (index, pane) in tabs.enumerated() where tabButtons.indices.contains(index) && closeButtons.indices.contains(index) {
            let label = renderedLabels[index]
            let selected = !showsNewTab && !showsGalaxyTab && !showsSideChatTab && workspace.layout.workPanel.selectedTabID == pane.id
            style(tabButtons[index], selected: selected)
            tabButtons[index].isEnabled = canInteract
            tabButtons[index].toolTip = canInteract ? "Show \(label) work tab" : workspace.workPanelInteractionMessage
            configureArrangementMenu(for: tabButtons[index], pane: pane)
            let isSplit = workspace.layout.splitPaneID == pane.id
            tabButtons[index].setAccessibilityValue(selected ? "Selected work tab" : (isSplit ? "Split work tab" : "Work tab"))
            closeButtons[index].isEnabled = workspace.canChangeWorkPanelPresentation
        }
    }

    private func configureArrangementMenu(for button: NSButton, pane: PaneInstance) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, _ action: Selector, enabled: Bool = true) {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = pane.id.uuidString
            item.isEnabled = enabled && workspace.canInteractWithWorkPanel
        }
        add("Move Left", #selector(moveTabLeft(_:)), enabled: workspace.canMovePane(pane.id, by: -1))
        add("Move Right", #selector(moveTabRight(_:)), enabled: workspace.canMovePane(pane.id, by: 1))
        menu.addItem(.separator())
        add("Snap Left", #selector(snapTabLeft(_:)))
        add("Snap Right", #selector(snapTabRight(_:)))
        add(workspace.layout.splitPaneID == pane.id ? "Dock as Tab" : "Split Below",
            #selector(splitTab(_:)), enabled: workspace.layout.workTabs.count >= 2)
        add("Maximize Pane", #selector(maximizeTab(_:)), enabled: workspace.layout.poppedPanes[pane.id] == nil)
        add(workspace.layout.poppedPanes[pane.id] == nil ? "Pop Out Pane" : "Redock Pane", #selector(popOutTab(_:)))
        button.menu = menu
    }

    private func menuPaneID(_ item: NSMenuItem) -> UUID? {
        (item.representedObject as? String).flatMap(UUID.init(uuidString:))
    }

    @objc private func moveTabLeft(_ item: NSMenuItem) {
        if let id = menuPaneID(item) { workspace.move(id, by: -1) }
    }

    @objc private func moveTabRight(_ item: NSMenuItem) {
        if let id = menuPaneID(item) { workspace.move(id, by: 1) }
    }

    @objc private func snapTabLeft(_ item: NSMenuItem) {
        if let id = menuPaneID(item) { workspace.usePaneAsPrimary(id) }
    }

    @objc private func snapTabRight(_ item: NSMenuItem) {
        if let id = menuPaneID(item) { workspace.snapPaneRight(id) }
    }

    @objc private func splitTab(_ item: NSMenuItem) {
        if let id = menuPaneID(item) { workspace.toggleWorkbenchSplit(id) }
    }

    @objc private func popOutTab(_ item: NSMenuItem) {
        if let id = menuPaneID(item) { workspace.togglePanePopOut(id) }
    }

    @objc private func maximizeTab(_ item: NSMenuItem) {
        if let id = menuPaneID(item) { workspace.togglePaneMaximized(id) }
    }

    @objc private func selectTab(_ sender: NSButton) {
        guard workspace.canInteractWithWorkPanel, let id = tabIDs[sender.tag] else { return }
        setGalaxySelected(false)
        setNewTabVisible(false)
        setSideChatSelected(false)
        workspace.selectWorkTab(id: id)
    }

    @objc func openGalaxyTab() {
        guard workspace.canInteractWithWorkPanel else { return }
        hasGalaxyTab = true
        setGalaxySelected(true)
        setNewTabVisible(false)
        setSideChatSelected(false)
    }

    @objc func closeGalaxyTab() {
        hasGalaxyTab = false
        setGalaxySelected(false)
        needsLayout = true
    }

    func setGalaxySelected(_ selected: Bool) {
        guard showsGalaxyTab != selected else { return }
        if selected { setSideChatSelected(false) }
        showsGalaxyTab = selected
        style(galaxyButton, selected: selected)
        galaxyButton.setAccessibilityValue(selected ? "Selected work tab" : "Work tab")
        refreshTabAppearance(tabs: workspace.layout.workTabs)
        refreshFixedControlState()
        onGalaxyChanged?(selected)
        needsLayout = true
    }

    func setNewTabVisible(_ visible: Bool) {
        guard showsNewTab != visible else { return }
        if visible { setGalaxySelected(false); setSideChatSelected(false) }
        showsNewTab = visible
        newTabSelectedPaneID = visible ? workspace.layout.workPanel.selectedTabID : nil
        refreshTabAppearance(tabs: workspace.layout.workTabs)
        refreshFixedControlState()
        onNewTabChanged?(visible)
        needsLayout = true
    }

    @objc private func openSideChatTab() {
        if let parentID = workspace.sideChat?.parentPaneID, !workspace.isPaneVisible(parentID) {
            workspace.focus(parentID)
        }
        guard let parentID = workspace.sideChat?.parentPaneID, workspace.isPaneVisible(parentID) else { return }
        setSideChatSelected(true)
    }

    @objc private func closeSideChatTab() { workspace.requestCloseSideChat() }

    func setSideChatSelected(_ selected: Bool) {
        guard showsSideChatTab != selected else { return }
        if selected {
            guard sideChatID != nil else { return }
            setGalaxySelected(false)
            setNewTabVisible(false)
        }
        showsSideChatTab = selected
        sideChatSelectedPaneID = selected ? workspace.layout.workPanel.selectedTabID : nil
        style(sideChatButton, selected: selected)
        sideChatButton.setAccessibilityValue(selected ? "Selected work tab" : "Work tab")
        refreshTabAppearance(tabs: workspace.layout.workTabs)
        refreshFixedControlState()
        workspace.setPanelSideChatPresented(selected)
        onSideChatChanged?(selected)
        needsLayout = true
    }

    func setExpanded(_ expanded: Bool) {
        let label = expanded ? "Restore work panel width" : "Expand work panel"
        expandButton.setAccessibilityLabel(label)
        expandButton.toolTip = label
        expandButton.image = NSImage(systemSymbolName: expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                                     accessibilityDescription: label)
        style(expandButton)
    }

    @objc private func openNewTab() {
        guard workspace.canInteractWithWorkPanel else { return }
        setNewTabVisible(true)
    }

    @objc private func closeNewTab() { setNewTabVisible(false) }

    @objc private func expandWorkPanel() { onExpand?() }

    @objc private func closeTab(_ sender: NSButton) {
        guard let id = closeIDs[sender.tag] else { return }
        workspace.requestClose(id)
    }

    @objc private func showOverflowMenu() {
        // Present after button tracking, as with New, so mouse-up cannot dismiss it.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.window != nil, !self.isHiddenOrHasHiddenAncestor,
                  self.overflowButton.isEnabled else { return }
            self.layoutSubtreeIfNeeded()
            guard !self.hiddenTabIDs.isEmpty else { return }
            self.overflowMenu.removeAllItems()
            for pane in self.workspace.layout.workTabs where self.hiddenTabIDs.contains(pane.id) {
                let item = NSMenuItem(title: self.workspace.workPanelLabel(for: pane),
                    action: #selector(self.selectOverflowTab(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = pane.id.uuidString
                item.image = NSImage(systemSymbolName: pane.kind.symbol, accessibilityDescription: nil)
                self.overflowMenu.addItem(item)
            }
            if let presenter = self.testingOverflowMenuPresenter {
                presenter(self.overflowMenu)
            } else {
                self.overflowMenu.popUp(positioning: nil,
                    at: NSPoint(x: 0, y: self.overflowButton.bounds.maxY), in: self.overflowButton)
            }
        }
    }

    @objc private func selectOverflowTab(_ sender: NSMenuItem) {
        guard workspace.canInteractWithWorkPanel,
              let raw = sender.representedObject as? String, let id = UUID(uuidString: raw),
              workspace.layout.workTabs.contains(where: { $0.id == id }) else { return }
        setGalaxySelected(false)
        setNewTabVisible(false)
        setSideChatSelected(false)
        workspace.selectWorkTab(id: id)
    }

    @objc private func collapseWorkPanel() {
        if let onClose { onClose(); return }
        workspace.setPanelCollapsed(true)
        if workspace.layout.workPanel.isPanelCollapsed { setNewTabVisible(false) }
    }

    private func style(_ button: WorkPanelChromeButton, selected: Bool = false, embedded: Bool = false) {
        button.isBordered = false
        if embedded { button.title = "" }
        button.font = .systemFont(ofSize: Spectrum.TypeSize.control, weight: selected ? .medium : .regular)
        let foreground = NSColor(selected ? Spectrum.text : Spectrum.secondary)
        button.contentTintColor = foreground
        button.attributedTitle = NSAttributedString(string: button.title, attributes: [
            .font: button.font as Any,
            .foregroundColor: foreground,
        ])
        button.image = button.image?.withSymbolConfiguration(
            NSImage.SymbolConfiguration(pointSize: embedded ? 10 : 12, weight: .regular)
                .applying(.init(paletteColors: [foreground])))
        if embedded { button.imagePosition = .imageOnly }
        button.selectedSurface = selected
        button.embeddedSurface = embedded
    }
}

/// Neutral desktop chrome that makes the visible control match its full native
/// click target while retaining AppKit accessibility and keyboard semantics.
private final class WorkPanelChromeButton: NSButton {
    var selectedSurface = false { didSet { needsDisplay = true } }
    var embeddedSurface = false { didSet { needsDisplay = true } }
    /// Space occupied by a separate trailing control, such as a work-tab close
    /// button. A positive value opts into centered custom content drawing.
    var contentTrailingInset: CGFloat = 0 { didSet { needsDisplay = true } }
    var centersIconAndTitle = false { didSet { needsDisplay = true } }

    private static let horizontalInset: CGFloat = 10

    func fitTitle(to width: CGFloat) {
        guard let image, !title.isEmpty else { return }
        let labelWidth = (title as NSString).size(withAttributes: [.font: font as Any]).width
        let requiredWidth = Self.horizontalInset * 2 + contentTrailingInset + image.size.width + 6 + labelWidth
        let position: NSControl.ImagePosition = width >= ceil(requiredWidth) ? .imageLeading : .imageOnly
        if position != imagePosition {
            imagePosition = position
            needsDisplay = true
        }
    }

    /// Borderless NSButton cells can reject transparent padding around their
    /// title and image. The visible rounded rectangle is the control, so every
    /// point inside that rectangle must return the native button itself.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, isEnabled, bounds.contains(point) else { return nil }
        return self
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: Spectrum.Radius.md, yRadius: Spectrum.Radius.md)
        if !embeddedSurface && (selectedSurface || isHighlighted) {
            NSColor(isHighlighted ? Spectrum.interactive : Spectrum.selection).setFill()
            path.fill()
        }
        let highContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        if !embeddedSurface && highContrast {
            NSColor(Spectrum.edge).withAlphaComponent(highContrast ? 1 : 0.25).setStroke()
            path.lineWidth = 1
            path.stroke()
        }
        if window?.firstResponder === self {
            NSColor.keyboardFocusIndicatorColor.setStroke()
            path.lineWidth = 2
            path.stroke()
        }
        if centersIconAndTitle || contentTrailingInset > 0 {
            drawCenteredContent(reservingTrailing: contentTrailingInset)
        } else {
            super.draw(dirtyRect)
        }
    }

    private func drawCenteredContent(reservingTrailing trailing: CGFloat) {
        let horizontalInset = imagePosition == .imageOnly ? 4 : Self.horizontalInset
        let contentRect = bounds.insetBy(dx: horizontalInset, dy: 0)
        let usableRect = NSRect(
            x: contentRect.minX,
            y: contentRect.minY,
            width: max(0, contentRect.width - trailing),
            height: contentRect.height
        )
        guard usableRect.width > 0 else { return }

        let titleAttributes: [NSAttributedString.Key: Any] = [
            .font: font ?? .systemFont(ofSize: NSFont.systemFontSize),
            .foregroundColor: contentTintColor ?? NSColor.labelColor,
        ]
        let visibleTitle = imagePosition == .imageOnly ? "" : title
        let titleSize = (visibleTitle as NSString).size(withAttributes: titleAttributes)
        let image = self.image.flatMap { $0.size.width <= usableRect.width ? $0 : nil }
        let imageSize = image?.size ?? .zero
        let gap: CGFloat = image == nil || visibleTitle.isEmpty ? 0 : 6
        let maximumTitleWidth = max(0, usableRect.width - imageSize.width - gap)
        let drawnTitleWidth = min(titleSize.width, maximumTitleWidth)
        let contentWidth = imageSize.width + gap + drawnTitleWidth
        var x = usableRect.midX - contentWidth / 2

        if let image {
            image.draw(in: NSRect(
                x: x,
                y: usableRect.midY - imageSize.height / 2,
                width: imageSize.width,
                height: imageSize.height
            ))
            x += imageSize.width + gap
        }

        guard drawnTitleWidth > 0 else { return }
        let titleRect = NSRect(
            x: x,
            y: usableRect.midY - titleSize.height / 2,
            width: drawnTitleWidth,
            height: titleSize.height
        )
        (visibleTitle as NSString).draw(
            with: titleRect,
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            attributes: titleAttributes
        )
    }
}
