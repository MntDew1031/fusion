import AppKit
import FusionCore
import Observation
import QuartzCore
import SwiftUI

/// Stable native ownership crosses the SwiftUI tab-visibility boundary. Pane
/// roots stay attached once; split slots supply geometry, never view ownership.
struct NativePaneScrollView: NSViewRepresentable {
    let workspace: WorkspaceStore
    let localWorker: NativeLocalWorkerTaskCoordinator?
    @Binding var preferredPanelWidth: Double
    let galaxy: WorkspaceGalaxyContent?
    @Environment(\.workspaceUsesChatToolbar) private var usesChatToolbar
    @Environment(\.fusionReduceMotion) private var reduceMotion
    @Environment(NativeChatLibraryService.self) private var chats: NativeChatLibraryService?
    @Environment(NativeModelConnectionStore.self) private var models: NativeModelConnectionStore?
    @Environment(NativeChatModelSelectionStore.self) private var chatModels: NativeChatModelSelectionStore?
    @Environment(NativeCodexSubscriptionStore.self) private var codex: NativeCodexSubscriptionStore?
    @Environment(NativeClaudeSubscriptionStore.self) private var claude: NativeClaudeSubscriptionStore?

    init(workspace: WorkspaceStore, localWorker: NativeLocalWorkerTaskCoordinator? = nil,
         preferredPanelWidth: Binding<Double> = .constant(0), galaxy: WorkspaceGalaxyContent? = nil) {
        self.workspace = workspace; self.localWorker = localWorker; _preferredPanelWidth = preferredPanelWidth
        self.galaxy = galaxy
    }
    func makeNSView(context: Context) -> PaneScrollContainer {
        let view = PaneScrollContainer(workspace: workspace, chats: chats, models: models, chatModels: chatModels, codex: codex, claude: claude, localWorker: localWorker, usesChatToolbar: usesChatToolbar, reduceMotion: reduceMotion)
        view.setGalaxyContent(galaxy)
        return view
    }
    func updateNSView(_ view: PaneScrollContainer, context: Context) {
        view.setGalaxyContent(galaxy)
        view.configure(workspace: workspace, chats: chats, models: models, chatModels: chatModels, codex: codex, claude: claude, localWorker: localWorker,
                       preferredWidth: preferredPanelWidth, reduceMotion: reduceMotion) { preferredPanelWidth = $0 }
    }

    @MainActor final class PaneScrollContainer: NSView, NSSplitViewDelegate {
        private final class PaneSplitView: NSSplitView {
            override var dividerColor: NSColor { NSColor(Spectrum.separator) }
        }
        private final class PanelCardBackground: NSView {
            override var isFlipped: Bool { true }
            override func hitTest(_ point: NSPoint) -> NSView? { nil }
            override func draw(_ dirtyRect: NSRect) {
                NSColor(Spectrum.contextPanel).setFill()
                NSBezierPath(roundedRect: bounds, xRadius: Spectrum.Radius.panel, yRadius: Spectrum.Radius.panel).fill()
            }
            override func viewDidChangeEffectiveAppearance() {
                super.viewDidChangeEffectiveAppearance()
                needsDisplay = true
            }
        }
        /// A closing chat is represented by pixels only; the live host leaves
        /// the responder and accessibility trees before the fade begins.
        private final class SideChatExitSnapshot: NSView {
            let image: NSImage
            init(image: NSImage) { self.image = image; super.init(frame: .zero); wantsLayer = true }
            required init?(coder: NSCoder) { nil }
            override var isFlipped: Bool { true }
            override func draw(_ dirtyRect: NSRect) { image.draw(in: bounds) }
            override func hitTest(_ point: NSPoint) -> NSView? { nil }
            override func isAccessibilityElement() -> Bool { false }
            override func accessibilityChildren() -> [Any]? { [] }
        }
        private struct PaneViewportLayout: Layout {
            func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
                proposal.replacingUnspecifiedDimensions()
            }

            func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
                // A pane can have a minimum size larger than its slot. Its
                // top and leading edges still belong at the viewport origin.
                subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
            }
        }

        private struct PaneViewport<Content: View>: View {
            let content: Content

            var body: some View { PaneViewportLayout { content }.clipped() }
        }

        private final class PaneHostingView<Content: View>: NSHostingView<PaneViewport<Content>> {
            convenience init(content: Content) { self.init(rootView: PaneViewport(content: content)) }

            required init(rootView: PaneViewport<Content>) {
                super.init(rootView: rootView)
                sizingOptions = []
                // A flexible SwiftUI child can draw beyond its proposed size.
                // The panel's tab strip must remain outside every host's viewport.
                clipsToBounds = true
                wantsLayer = true
                layer?.masksToBounds = true
            }

            required init?(coder: NSCoder) { nil }

            func setContent(_ content: Content) { rootView = PaneViewport(content: content) }

            override func hitTest(_ point: NSPoint) -> NSView? {
                guard !isHiddenOrHasHiddenAncestor,
                      bounds.contains(convert(point, from: superview)) else { return nil }
                return super.hitTest(point)
            }
        }

        private struct Entry {
            let presentation: RetainedPanePresentation
            let host: PaneHostingView<RetainedWorkspacePaneRoot>
        }
        private var workspace: WorkspaceStore
        private let usesChatToolbar: Bool
        private var entries: [UUID: Entry] = [:]
        private let visibleScreenFrames: @MainActor () -> [NSRect]
        private var paneWindows: [UUID: NativeWorkbenchPaneWindow] = [:]
        private var lastPopupFocusRequest: UUID?
        private let split = PaneSplitView()
        private let primarySlot = NSView()
        private let panelSlot = NSView()
        private let stackedSplit = PaneSplitView()
        private let upperSlot = NSView()
        private let lowerSlot = NSView()
        private var stackedFraction: CGFloat = 0.5
        private var lastResizeRequest: UUID?
        private let panelCardBackground = PanelCardBackground()
        private var tabBar: NativeWorkPanelTabBar
        private var newTabPage: PaneHostingView<WorkspaceNewTabPage>
        private var sideChatHost: PaneHostingView<NativeSideChatView>?
        private var sideChatExitSnapshot: SideChatExitSnapshot?
        private var sideChatExitToken = UUID()
        private var reduceMotion: Bool
        private var summaryCard: PaneHostingView<ConversationSummaryCard>
        private let galaxyPresentation = WorkspaceGalaxyPresentation()
        private lazy var galaxyHost = PaneHostingView(content: WorkspaceGalaxyHost(presentation: galaxyPresentation))
        private var compactBar: NSHostingView<WorkspaceCompactPanelSwitcher>
        private var chats: NativeChatLibraryService?
        private var models: NativeModelConnectionStore?
        private var chatModels: NativeChatModelSelectionStore?
        private var codex: NativeCodexSubscriptionStore?
        private var claude: NativeClaudeSubscriptionStore?
        private var localWorker: NativeLocalWorkerTaskCoordinator?
        private var preferredWidth: Double = 0
        private var widthChanged: (Double) -> Void = { _ in }
        private var renderedLayout: WorkspaceLayout?
        private var renderedFocus: UUID?
        private var renderedCompact = false
        private var isLayingOut = false
        private var observationArmed = false
        private var observationOwner = UUID()
        private var lastAllocation = NSRect.zero
        private var lastPanelVisible = false
        private var lastWidth: Double = -1
        private var lastMinimums: HorizontalMinimums?
        private var renderedTabBarLayout: WorkspaceLayout?
        private var renderedTabBarCanInteract: Bool?
        private var renderedTabBarLabels: [String] = []
        private var renderedSummaryVisible = false
        private var renderedNewWorkTabRequest: UUID?
        private var renderedSideChatID: UUID?
        private var renderedSideChatKeeping = false
        private var panelExpanded = false
        private var lastExpanded = false
        private static let minimumChatWidth: CGFloat = 350
        private static let readableChatWidth: CGFloat = 600

        private struct HorizontalMinimums: Equatable {
            let primary: CGFloat
            let panel: CGFloat

            func dividerRange(width: CGFloat, divider: CGFloat) -> ClosedRange<CGFloat> {
                let available = max(0, width - divider)
                // During marked text or a modal review, a temporarily narrow
                // window cannot switch panes. Keep both live slots valid.
                let fraction = min(1, available / (primary + panel))
                let lower = primary * fraction
                return lower...max(lower, available - panel * fraction)
            }
        }

        private func minimumContentWidth(for id: UUID?) -> CGFloat {
            switch workspace.layout.panes.first(where: { $0.id == id })?.kind {
            case .chat: Self.minimumChatWidth
            case .code: NativeIDELayout.minimumEditorWidth
            default: 0
            }
        }

        private var horizontalMinimums: HorizontalMinimums {
            let layout = workspace.layout
            let panelContent: CGFloat
            if tabBar.showsSideChatTab { panelContent = Self.minimumChatWidth }
            else if tabBar.showsNewTab || tabBar.showsGalaxyTab { panelContent = 0 }
            else {
                panelContent = max(minimumContentWidth(for: layout.workPanel.selectedTabID),
                                   minimumContentWidth(for: layout.splitPaneID))
            }
            return HorizontalMinimums(primary: max(300, minimumContentWidth(for: layout.workPanel.primaryPaneID)),
                                      panel: max(280, panelContent + 2 * Spectrum.Space.md))
        }

        private var soleEmptyCodeCanFold: Bool {
            let layout = workspace.layout
            guard layout.workTabs.count == 1, layout.splitPaneID == nil,
                  let primary = layout.panes.first(where: { $0.id == layout.workPanel.primaryPaneID }),
                  primary.kind == .chat, layout.focusedPaneID == primary.id,
                  let code = layout.workTabs.first, code.kind == .code,
                  layout.workPanel.selectedTabID == code.id,
                  !panelExpanded, !workspace.hasPendingConfirmation,
                  workspace.canChangeWorkPanelPresentation,
                  workspace.workPanelLabel(for: code) != "Git Changes",
                  workspace.projects?.editors.pane(paneID: code.id)?.buffers.isEmpty != false else { return false }
            if let projects = workspace.projects {
                guard projects.phase == .idle else { return false }
                if let preview = projects.filePreview, preview.state != .idle { return false }
            }
            return true
        }

        var workPanelTabBar: NativeWorkPanelTabBar { tabBar }
        var isNewTabPageVisible: Bool { !newTabPage.isHidden }
        var isSideChatVisible: Bool { sideChatHost?.isHidden == false }
        var isSummaryCardVisible: Bool { !summaryCard.isHidden }

        override var isFlipped: Bool { true }
        var retainedPaneCount: Int { entries.count }
        var visiblePaneIDs: Set<UUID> { Set(entries.filter { !$0.value.host.isHidden }.map(\.key)) }
        func paneHost(for id: UUID) -> NSView? { entries[id]?.host }
        func paneWindow(for id: UUID) -> NSWindow? { paneWindows[id] }

        func resizeBrowserViewport(workspace owner: WorkspaceStore, paneID: UUID,
                                   webView: NSView, size: NSSize) -> Bool {
            guard workspace === owner, !workspace.workPanelCompactMode, !panelExpanded,
                  workspace.maximizedPaneID == nil, workspace.layout.splitPaneID == nil,
                  workspace.isPaneVisible(paneID), let host = entries[paneID]?.host,
                  webView.isDescendant(of: host), !host.isHidden,
                  let window, let content = window.contentView, let screen = window.screen else { return false }
            let primary = paneID == workspace.layout.workPanel.primaryPaneID
            let panelWidth = size.width + panelSlot.bounds.width - webView.bounds.width
            let minimums = horizontalMinimums
            guard primary || panelWidth >= minimums.panel else { return false }
            let extraWidth = primary ? size.width - webView.bounds.width :
                max(0, panelWidth + minimums.primary + split.dividerThickness - lastAllocation.width)
            let widened = NSSize(width: content.bounds.width + extraWidth, height: content.bounds.height)
            func fits(_ size: NSSize) -> Bool {
                let frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
                return size.width > 0 && size.height > 0 &&
                    frame.width >= window.minSize.width && frame.height >= window.minSize.height &&
                    frame.width <= screen.visibleFrame.width && frame.height <= screen.visibleFrame.height
            }
            guard fits(widened) else { return false }
            let oldFrame = window.frame, oldWidth = preferredWidth
            if !primary { preferredWidth = Double(panelWidth) }
            window.setContentSize(widened)
            needsLayout = true
            content.layoutSubtreeIfNeeded()
            // Width can change toolbar wrapping, so measure its height before resizing vertically.
            let desired = NSSize(width: content.bounds.width,
                                 height: content.bounds.height + size.height - webView.bounds.height)
            if fits(desired) {
                window.setContentSize(desired)
                needsLayout = true
                content.layoutSubtreeIfNeeded()
                if abs(webView.bounds.width - size.width) <= 1 && abs(webView.bounds.height - size.height) <= 1 {
                    if !primary { widthChanged(preferredWidth) }
                    return true
                }
            }
            preferredWidth = oldWidth
            window.setFrame(oldFrame, display: true)
            needsLayout = true
            content.layoutSubtreeIfNeeded()
            return false
        }

        init(workspace: WorkspaceStore, chats: NativeChatLibraryService? = nil, models: NativeModelConnectionStore? = nil,
             chatModels: NativeChatModelSelectionStore? = nil, codex: NativeCodexSubscriptionStore? = nil,
             claude: NativeClaudeSubscriptionStore? = nil, localWorker: NativeLocalWorkerTaskCoordinator? = nil,
             usesChatToolbar: Bool = false, reduceMotion: Bool = false,
             visibleScreenFrames: @escaping @MainActor () -> [NSRect] = { NSScreen.screens.map(\.visibleFrame) }) {
            self.visibleScreenFrames = visibleScreenFrames
            self.usesChatToolbar = usesChatToolbar
            self.reduceMotion = reduceMotion
            self.workspace = workspace; self.chats = chats; self.models = models
            self.chatModels = chatModels; self.codex = codex; self.claude = claude; self.localWorker = localWorker
            tabBar = NativeWorkPanelTabBar(workspace: workspace)
            newTabPage = PaneHostingView(content: WorkspaceNewTabPage(workspace: workspace, dismiss: {}))
            summaryCard = PaneHostingView(content: ConversationSummaryCard(workspace: workspace))
            compactBar = NSHostingView(rootView: WorkspaceCompactPanelSwitcher(workspace: workspace))
            super.init(frame: .zero)
            split.isVertical = true; split.dividerStyle = .thin; split.delegate = self
            split.addArrangedSubview(primarySlot); split.addArrangedSubview(panelSlot)
            addSubview(split)
            addSubview(panelCardBackground)
            stackedSplit.isVertical = false; stackedSplit.dividerStyle = .thin; stackedSplit.delegate = self
            stackedSplit.addArrangedSubview(upperSlot); stackedSplit.addArrangedSubview(lowerSlot)
            stackedSplit.isHidden = true
            addSubview(stackedSplit)
            newTabPage.isHidden = true
            summaryCard.isHidden = true
            addSubview(summaryCard); addSubview(newTabPage)
            galaxyHost.isHidden = true
            addSubview(galaxyHost)
            compactBar.sizingOptions = []
            addSubview(tabBar); addSubview(compactBar)
            tabBar.onNewTabChanged = { [weak self] visible in
                guard let self else { return }
                self.workspace.setNewTabPagePresented(visible)
                self.needsLayout = true
            }
            tabBar.onGalaxyChanged = { [weak self] visible in
                guard let self else { return }
                self.workspace.setPanelGalaxyPresented(visible)
                self.needsLayout = true
            }
            tabBar.onSideChatChanged = { [weak self] _ in self?.needsLayout = true }
            tabBar.onExpand = { [weak self] in
                guard let self else { return }
                self.panelExpanded.toggle()
                self.tabBar.setExpanded(self.panelExpanded)
                self.needsLayout = true
            }
            tabBar.onClose = { [weak self] in
                guard let self else { return }
                self.workspace.setPanelCollapsed(true)
                if self.workspace.layout.workTabs.isEmpty {
                    self.tabBar.setGalaxySelected(false)
                    self.workspace.setSummaryPanelCollapsed(true)
                    self.tabBar.setNewTabVisible(false)
                } else if self.workspace.layout.workPanel.isPanelCollapsed {
                    self.tabBar.setGalaxySelected(false)
                    self.tabBar.setNewTabVisible(false)
                }
            }
            configureNewTabPage()
            wantsLayer = true; layer?.masksToBounds = true
            configure(workspace: workspace, chats: chats, models: models, chatModels: chatModels, codex: codex, claude: claude, localWorker: localWorker)
        }
        required init?(coder: NSCoder) { nil }

        func setGalaxyContent(_ content: WorkspaceGalaxyContent?) {
            galaxyPresentation.setContent(content)
        }

        var visibleGalaxyFrame: NSRect? { galaxyHost.isHidden ? nil : galaxyHost.frame }

        private func configureNewTabPage() {
            newTabPage.setContent(WorkspaceNewTabPage(workspace: workspace, dismiss: { [weak self] in
                self?.tabBar.setNewTabVisible(false)
            }, openGalaxy: { [weak self] in
                guard let self, self.workspace.canInteractWithWorkPanel else { return }
                self.tabBar.openGalaxyTab()
            }))
        }

        func configure(workspace: WorkspaceStore, chats: NativeChatLibraryService? = nil,
                       models: NativeModelConnectionStore? = nil, chatModels: NativeChatModelSelectionStore? = nil,
                       codex: NativeCodexSubscriptionStore? = nil, claude: NativeClaudeSubscriptionStore? = nil,
                       localWorker: NativeLocalWorkerTaskCoordinator? = nil,
                       preferredWidth: Double? = nil,
                       reduceMotion: Bool? = nil,
                       widthChanged: ((Double) -> Void)? = nil) {
            if let reduceMotion, reduceMotion != self.reduceMotion {
                self.reduceMotion = reduceMotion
                if reduceMotion { cancelSideChatExit(); sideChatHost?.layer?.removeAnimation(forKey: "sideChatEnter") }
            }
            if self.workspace !== workspace {
                cancelSideChatExit()
                resignOwnedResponder()
                for id in Array(paneWindows.keys) { removePaneWindow(id, redock: false) }
                lastPopupFocusRequest = nil
                entries.values.forEach { $0.host.removeFromSuperview() }
                entries.removeAll()
                self.workspace = workspace
                self.chats = chats; self.models = models
                self.chatModels = chatModels; self.codex = codex; self.claude = claude; self.localWorker = localWorker
                tabBar.update(workspace: workspace)
                tabBar.closeGalaxyTab()
                tabBar.setNewTabVisible(false)
                if let sideChatHost { resignResponder(in: sideChatHost); sideChatHost.removeFromSuperview() }
                sideChatHost = nil
                renderedSideChatID = nil
                configureNewTabPage()
                summaryCard.setContent(ConversationSummaryCard(workspace: workspace))
                compactBar.rootView = WorkspaceCompactPanelSwitcher(workspace: workspace)
                renderedLayout = nil; renderedTabBarLayout = nil; renderedTabBarCanInteract = nil
                renderedNewWorkTabRequest = nil; lastResizeRequest = nil
                observationArmed = false; observationOwner = UUID()
            }
            if let chats { self.chats = chats }
            if let models { self.models = models }
            if let chatModels { self.chatModels = chatModels }
            if let codex { self.codex = codex }
            if let claude { self.claude = claude }
            if let localWorker { self.localWorker = localWorker }
            if let preferredWidth, preferredWidth.isFinite { self.preferredWidth = min(1800, max(0, preferredWidth)) }
            if let widthChanged { self.widthChanged = widthChanged }
            if tabBar.showsNewTab && !workspace.isNewTabPagePresented { tabBar.setNewTabVisible(false) }
            if tabBar.showsGalaxyTab && !workspace.isPanelGalaxyPresented { tabBar.setGalaxySelected(false) }
            if tabBar.showsSideChatTab && !workspace.isPanelSideChatPresented { tabBar.setSideChatSelected(false) }
            let canInteract = workspace.canInteractWithWorkPanel
            let tabLabels = workspace.layout.workTabs.map { workspace.workPanelLabel(for: $0) }
            let sideChatID = workspace.sideChat?.pane.paneID
            if renderedTabBarLayout != workspace.layout || renderedTabBarCanInteract != canInteract ||
                renderedTabBarLabels != tabLabels || renderedSideChatID != sideChatID ||
                renderedSideChatKeeping != workspace.sideChatKeeping {
                tabBar.update(workspace: workspace)
                renderedTabBarLayout = workspace.layout
                renderedTabBarCanInteract = canInteract
                renderedTabBarLabels = tabLabels
                renderedSideChatKeeping = workspace.sideChatKeeping
            }
            if workspace.isPanelSideChatPresented && !tabBar.showsSideChatTab {
                tabBar.setSideChatSelected(true)
            }
            if renderedSideChatID != sideChatID {
                if let sideChatHost {
                    if sideChatID == nil { beginSideChatExit(from: sideChatHost) }
                    resignResponder(in: sideChatHost)
                    sideChatHost.removeFromSuperview()
                }
                sideChatHost = nil
                renderedSideChatID = sideChatID
                if let side = workspace.sideChat {
                    cancelSideChatExit()
                    let host = PaneHostingView(content: NativeSideChatView(workspace: workspace, chat: side.pane,
                        modelKey: side.modelKey, models: models, chatModels: chatModels, codex: codex, claude: claude))
                    host.isHidden = true
                    addSubview(host)
                    sideChatHost = host
                }
            }
            if let request = workspace.newWorkTabRequest, request != renderedNewWorkTabRequest {
                renderedNewWorkTabRequest = request
                tabBar.setNewTabVisible(true)
            }
            let live = workspace.isClosed ? Set<UUID>() : Set(workspace.layout.panes.map(\.id))
            for id in Set(entries.keys).subtracting(live) {
                removePaneWindow(id, redock: false)
                if let host = entries[id]?.host { resignResponder(in: host); host.removeFromSuperview() }
                entries[id] = nil
            }
            for pane in workspace.layout.panes where live.contains(pane.id) {
                if entries[pane.id] == nil {
                    let state = RetainedPanePresentation()
                    state.chats = self.chats; state.models = self.models
                    state.chatModels = self.chatModels; state.codex = self.codex; state.claude = self.claude
                    state.localWorker = self.localWorker
                    let host = PaneHostingView(content: RetainedWorkspacePaneRoot(workspace: workspace, pane: pane, presentation: state, usesChatToolbar: usesChatToolbar))
                    host.isHidden = true
                    // All panes are siblings for their entire lifetime. Reordering
                    // or role exchange must never remove a root from its window.
                    addSubview(host)
                    entries[pane.id] = Entry(presentation: state, host: host)
                }
                let state = entries[pane.id]!.presentation
                if state.chats !== self.chats { state.chats = self.chats }
                if state.models !== self.models { state.models = self.models }
                if state.chatModels !== self.chatModels { state.chatModels = self.chatModels }
                if state.codex !== self.codex { state.codex = self.codex }
                if state.claude !== self.claude { state.claude = self.claude }
                if state.localWorker !== self.localWorker { state.localWorker = self.localWorker }
            }
            let summaryVisible = !workspace.isSummaryPanelCollapsed &&
                ConversationSummaryCard.canShowInWorkPanel(workspace: workspace)
            if renderedSummaryVisible != summaryVisible { tabBar.update(workspace: workspace) }
            if renderedLayout != workspace.layout || renderedFocus != workspace.layout.focusedPaneID ||
                renderedSummaryVisible != summaryVisible ||
                renderedCompact != workspace.workPanelCompactMode || lastWidth != self.preferredWidth {
                renderedLayout = workspace.layout; renderedFocus = workspace.layout.focusedPaneID
                renderedSummaryVisible = summaryVisible
                renderedCompact = workspace.workPanelCompactMode
                needsLayout = true
            }
            observeWorkspace()
        }

        private func cancelSideChatExit() {
            sideChatExitToken = UUID()
            sideChatExitSnapshot?.layer?.removeAnimation(forKey: "sideChatExit")
            sideChatExitSnapshot?.removeFromSuperview()
            sideChatExitSnapshot = nil
        }

        private func beginSideChatExit(from host: PaneHostingView<NativeSideChatView>) {
            cancelSideChatExit()
            guard !reduceMotion, !host.isHidden, window != nil,
                  host.bounds.width > 0, host.bounds.height > 0,
                  let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let image = NSImage(size: host.bounds.size)
            image.addRepresentation(bitmap)
            let snapshot = SideChatExitSnapshot(image: image)
            snapshot.frame = host.frame
            addSubview(snapshot)
            sideChatExitSnapshot = snapshot
            let token = sideChatExitToken
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = host.layer?.presentation()?.opacity ?? 1
            fade.toValue = 0
            fade.duration = FusionMotion.exitDuration
            snapshot.layer?.opacity = 0
            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self, weak snapshot] in
                DispatchQueue.main.async { [weak self, weak snapshot] in
                    guard let self, let snapshot, self.sideChatExitToken == token,
                          self.sideChatExitSnapshot === snapshot else { return }
                    self.cancelSideChatExit()
                }
            }
            snapshot.layer?.add(fade, forKey: "sideChatExit")
            CATransaction.commit()
        }

        private func beginSideChatEnter(on host: PaneHostingView<NativeSideChatView>) {
            host.layer?.removeAnimation(forKey: "sideChatEnter")
            guard !reduceMotion, window != nil else { return }
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.toValue = 1
            fade.duration = FusionMotion.enterDuration
            host.layer?.add(fade, forKey: "sideChatEnter")
        }

        private func observeWorkspace() {
            guard !observationArmed else { return }
            observationArmed = true
            let token = observationOwner
            withObservationTracking {
                _ = workspace.layout; _ = workspace.keyboardFocusRequest; _ = workspace.isClosed
                _ = workspace.destination
                _ = workspace.isNewTabPagePresented; _ = workspace.isPanelGalaxyPresented
                _ = workspace.isPanelSideChatPresented; _ = workspace.sideChat?.pane.paneID
                _ = workspace.sideChatKeeping
                _ = workspace.layout.workTabs.map { workspace.workPanelLabel(for: $0) }
                _ = workspace.workPanelCompactMode; _ = workspace.canChangeWorkPanelPresentation
                _ = workspace.newWorkTabRequest; _ = workspace.isSummaryPanelCollapsed
                _ = workspace.maximizedPaneID; _ = workspace.workbenchResizeRequest
                _ = ConversationSummaryCard.hasContent(workspace: workspace)
            } onChange: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.observationOwner == token else { return }
                    self.observationArmed = false
                    self.configure(workspace: self.workspace)
                    // A finished review may now allow compact geometry.
                    self.needsLayout = true
                }
            }
        }

        override func setFrameSize(_ newSize: NSSize) {
            guard newSize != frame.size else { return }
            if sideChatExitSnapshot != nil { cancelSideChatExit() }
            super.setFrameSize(newSize); needsLayout = true
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { cancelSideChatExit(); sideChatHost?.layer?.removeAnimation(forKey: "sideChatEnter") }
            if window == nil, workspace.isClosed {
                for id in Array(paneWindows.keys) { removePaneWindow(id, redock: false) }
            }
            needsLayout = true
        }

        private func panelOverlay(at point: NSPoint) -> NSView? {
            let overlays: [NSView?] = [tabBar, compactBar, sideChatHost, newTabPage, galaxyHost]
            return overlays.compactMap { $0 }.first { !$0.isHidden && $0.frame.contains(point) }
        }

        /// Route chrome and visible accessories before the split slots and retained panes.
        override func hitTest(_ point: NSPoint) -> NSView? {
            let local = convert(point, from: superview)
            guard let overlay = panelOverlay(at: local) else { return super.hitTest(point) }
            // The tab strip resolves its buttons in its own coordinates.
            let hitPoint = overlay === tabBar ? tabBar.convert(local, from: self) : local
            return overlay.hitTest(hitPoint) ?? overlay
        }

        override func accessibilityHitTest(_ point: NSPoint) -> Any? {
            if let window {
                let local = convert(window.convertPoint(fromScreen: point), from: nil)
                if let overlay = panelOverlay(at: local),
                   let target = overlay.accessibilityHitTest(point) {
                    return target
                }
            }
            return super.accessibilityHitTest(point)
        }

        override func layout() {
            super.layout()
            guard !isLayingOut else { return }
            isLayingOut = true
            defer { isLayingOut = false }
            let safe = bounds.intersection(safeAreaRect)
            let usable = window.map { safe.intersection(convert($0.contentLayoutRect, from: nil)) } ?? safe
            guard !usable.isNull, usable.width > 0, usable.height > 0 else { return }
            reconcilePaneWindows()
            let hasTabs = !workspace.layout.workTabs.isEmpty
            let showAccessory = tabBar.showsNewTab || tabBar.showsGalaxyTab || tabBar.showsSideChatTab
            let maximized = workspace.maximizedPaneID
            let minimums = horizontalMinimums
            let twoPaneWidth = max(581, minimums.primary + minimums.panel + split.dividerThickness,
                soleEmptyCodeCanFold ? Self.readableChatWidth + minimums.panel + split.dividerThickness : 0)
            let desiredCompact = (hasTabs || showAccessory) && usable.width < twoPaneWidth
            if workspace.workPanelCompactMode != desiredCompact {
                workspace.setWorkPanelCompactMode(desiredCompact)
            }
            let compact = workspace.workPanelCompactMode && (hasTabs || showAccessory)
            let summaryVisible = renderedSummaryVisible
            let panelVisible = workspace.layout.isWorkPanelVisible || summaryVisible ||
                tabBar.showsNewTab || tabBar.showsGalaxyTab || tabBar.showsSideChatTab
            let canvasVisible = workspace.destination.paneKind != nil && !workspace.isClosed
            let showSwitcher = compact && hasTabs && canvasVisible && maximized == nil
            let switchHeight: CGFloat = showSwitcher ? 32 : 0
            compactBar.isHidden = !showSwitcher
            assign(compactBar, NSRect(x: usable.minX, y: usable.minY, width: usable.width, height: switchHeight))
            let allocation = NSRect(x: usable.minX, y: usable.minY + switchHeight,
                                    width: usable.width, height: max(0, usable.height - switchHeight))
            let twoRegions = panelVisible && !compact && canvasVisible && maximized == nil
            let splitContentWidth = max(0, allocation.width - split.dividerThickness)
            let dividerRange = minimums.dividerRange(width: allocation.width, divider: split.dividerThickness)
            let defaultPanelWidth = min(520, max(360, allocation.width * 0.38))
            func dividerPosition(forPanelWidth width: CGFloat) -> CGFloat {
                min(dividerRange.upperBound, max(dividerRange.lowerBound, splitContentWidth - width))
            }
            if let request = workspace.workbenchResizeRequest, lastResizeRequest != request.id {
                lastResizeRequest = request.id
                let direction = CGFloat(request.direction)
                if workspace.layout.focusedPaneID == workspace.layout.splitPaneID {
                    stackedFraction = min(0.8, max(0.2, stackedFraction - direction * 0.08))
                } else if twoRegions {
                    let preferred = preferredWidth > 0 ? CGFloat(preferredWidth) : defaultPanelWidth
                    let current = splitContentWidth - dividerPosition(forPanelWidth: preferred)
                    let sign: CGFloat = workspace.layout.focusedPaneID == workspace.layout.workPanel.primaryPaneID ? -1 : 1
                    let newWidth = Double(splitContentWidth - dividerPosition(forPanelWidth: current + sign * direction * 40))
                    preferredWidth = newWidth
                    let owner = observationOwner
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.observationOwner == owner, self.preferredWidth == newWidth else { return }
                        self.widthChanged(newWidth)
                    }
                }
            }
            split.isHidden = !twoRegions
            if twoRegions && (allocation != lastAllocation || !lastPanelVisible || lastWidth != preferredWidth ||
                              lastExpanded != panelExpanded || lastMinimums != minimums) {
                assign(split, allocation)
                split.adjustSubviews()
                let preferred = panelExpanded ? allocation.width * 0.68 :
                    preferredWidth > 0 ? CGFloat(preferredWidth) : defaultPanelWidth
                split.setPosition(dividerPosition(forPanelWidth: preferred), ofDividerAt: 0)
            }
            lastMinimums = minimums
            lastAllocation = allocation; lastPanelVisible = twoRegions; lastWidth = preferredWidth; lastExpanded = panelExpanded
            let primaryRect = twoRegions ? convert(primarySlot.bounds, from: primarySlot) : allocation
            let panelRect = twoRegions ? convert(panelSlot.bounds, from: panelSlot) : allocation
            let selected = workspace.layout.workPanel.selectedTabID
            let showPanel = canvasVisible && panelVisible && maximized == nil &&
                (!compact || showAccessory || workspace.layout.focusedPaneID != workspace.layout.workPanel.primaryPaneID)
            let cardRect = showPanel ? panelRect.insetBy(dx: Spectrum.Space.md, dy: Spectrum.Space.md) : panelRect
            panelCardBackground.isHidden = !showPanel
            assign(panelCardBackground, cardRect)
            tabBar.isHidden = !showPanel
            let tabHeight = showPanel ? min(NativeWorkPanelTabBar.chromeHeight, cardRect.height) : 0
            // Chrome and content are adjacent slices of the same card. Every
            // tab uses this content slot, including non-scrolling headers.
            let (tabRect, contentRect) = cardRect.divided(atDistance: tabHeight, from: .minYEdge)
            assign(tabBar, tabRect)
            let hasStack = twoRegions && workspace.layout.splitPaneID != nil && !showAccessory
            stackedSplit.isHidden = !hasStack
            if hasStack {
                assign(stackedSplit, contentRect)
                stackedSplit.adjustSubviews()
                let available = max(0, contentRect.height - stackedSplit.dividerThickness)
                let minimum = min(120, available * 0.5)
                stackedSplit.setPosition(min(available - minimum, max(minimum, available * stackedFraction)), ofDividerAt: 0)
            }
            let showNewTab = showPanel && tabBar.showsNewTab
            newTabPage.isHidden = !showNewTab
            let showSideChat = showPanel && tabBar.showsSideChatTab
            if let sideChatHost {
                if !showSideChat && !sideChatHost.isHidden { resignResponder(in: sideChatHost) }
                let becameVisible = showSideChat && sideChatHost.isHidden
                sideChatHost.isHidden = !showSideChat
                assign(sideChatHost, contentRect)
                if becameVisible { beginSideChatEnter(on: sideChatHost) }
                if !showSideChat { sideChatHost.layer?.removeAnimation(forKey: "sideChatEnter") }
            }
            let fullGalaxy = workspace.destination == .memory && !workspace.isClosed
            let showGalaxy = fullGalaxy || (showPanel && tabBar.showsGalaxyTab)
            if !showGalaxy && !galaxyHost.isHidden { resignResponder(in: galaxyHost) }
            galaxyPresentation.setVisible(showGalaxy)
            galaxyHost.isHidden = !showGalaxy
            assign(galaxyHost, fullGalaxy ? usable : contentRect)
            summaryCard.isHidden = !(showPanel && summaryVisible && !showAccessory)
            assign(newTabPage, contentRect)
            assign(summaryCard, contentRect)
            // Resign the old responder before hiding; never commit marked text.
            for (id, entry) in entries {
                if workspace.layout.poppedPanes[id] != nil {
                    // SwiftUI measures the container before it has a window to own the pop-outs.
                    let attached = paneWindows[id].map { $0.contentView === entry.host && entry.host.window === $0 } ?? false
                    entry.host.isHidden = !attached
                    entry.host.layer?.cornerRadius = 0
                    entry.presentation.showsHeader = true
                    entry.presentation.isPrimary = true
                    entry.presentation.isVisible = attached
                    continue
                }
                let accessoryCoversPane = showAccessory && (id == selected || (compact && showPanel))
                let visible = workspace.isPaneVisible(id) && !accessoryCoversPane
                if !visible && !entry.host.isHidden { resignResponder(in: entry.host) }
                let isPrimary = id == workspace.layout.workPanel.primaryPaneID
                let rectangle: NSRect
                if maximized == id { rectangle = allocation }
                else if isPrimary { rectangle = primaryRect }
                else if hasStack {
                    let slot = id == workspace.layout.splitPaneID ? lowerSlot : upperSlot
                    rectangle = convert(slot.bounds, from: slot)
                } else { rectangle = contentRect }
                if visible || entry.host.frame.size == .zero { assign(entry.host, rectangle) }
                entry.host.layer?.cornerRadius = isPrimary ? 0 : Spectrum.Radius.panel
                entry.host.layer?.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
                let becameVisible = visible && entry.host.isHidden
                if entry.host.isHidden == visible { entry.host.isHidden = !visible }
                let showHeader = isPrimary || hasStack || maximized == id
                if entry.presentation.showsHeader != showHeader { entry.presentation.showsHeader = showHeader }
                if entry.presentation.isPrimary != isPrimary { entry.presentation.isPrimary = isPrimary }
                if entry.presentation.isVisible != visible { entry.presentation.isVisible = visible }
                if becameVisible {
                    resumeRevealedEditorFocus(in: entry.host)
                    entry.host.needsLayout = true
                }
                assert(!visible || isPrimary || id == selected || id == workspace.layout.splitPaneID || id == maximized)
            }
        }

        private func reconcilePaneWindows() {
            for id in Array(paneWindows.keys) where workspace.layout.poppedPanes[id] == nil {
                removePaneWindow(id, redock: !workspace.isClosed)
            }
            guard let parent = window, !workspace.isClosed, !workspace.layout.poppedPanes.isEmpty else { return }
            let screens = visibleScreenFrames()
            for (id, frame) in workspace.layout.poppedPanes {
                guard let entry = entries[id], let pane = workspace.layout.panes.first(where: { $0.id == id }) else { continue }
                if let panel = paneWindows[id] {
                    panel.title = workspace.label(for: pane)
                    continue
                }
                guard let panel = NativeWorkbenchPaneWindow(frame: frame, parent: parent, visibleScreens: screens) else {
                    workspace.restoreDockedPanePresentation()
                    for detachedID in Array(paneWindows.keys) { removePaneWindow(detachedID, redock: true) }
                    return
                }
                panel.title = workspace.label(for: pane)
                panel.appearance = parent.effectiveAppearance
                paneWindows[id] = panel
                workspace.registerPoppedPaneWindow(panel, paneID: id)
                resignResponder(in: entry.host)
                entry.host.removeFromSuperview()
                panel.contentView = entry.host
                panel.requestRedock = { [weak self] in self?.workspace.togglePanePopOut(id) }
                panel.frameChanged = { [weak self] frame in self?.workspace.recordPoppedPaneFrame(id, frame: frame) }
                panel.focused = { [weak self] in self?.workspace.recordKeyboardFocus(id) }
                if workspace.layout.focusedPaneID == id {
                    panel.makeKeyAndOrderFront(nil)
                    if workspace.keyboardFocusRequest?.paneID != id {
                        let owner = workspace
                        DispatchQueue.main.async { [weak self, weak owner, weak panel] in
                            guard let self, let owner, let panel, self.workspace === owner,
                                  self.paneWindows[id] === panel, panel.isKeyWindow, owner.layout.focusedPaneID == id else { return }
                            owner.focus(id)
                        }
                    }
                } else { panel.orderFront(nil) }
            }
            if let request = workspace.keyboardFocusRequest, request.requestID != lastPopupFocusRequest,
               let panel = paneWindows[request.paneID] {
                lastPopupFocusRequest = request.requestID
                if !panel.isKeyWindow { panel.makeKeyAndOrderFront(nil) }
            }
        }

        private func removePaneWindow(_ id: UUID, redock: Bool) {
            guard let panel = paneWindows.removeValue(forKey: id) else { return }
            let wasKey = panel.isKeyWindow
            workspace.unregisterPoppedPaneWindow(panel, paneID: id)
            let host = entries[id]?.host
            if let host, let responder = panel.firstResponder as? NSView,
               responder === host || responder.isDescendant(of: host) {
                panel.makeFirstResponder(nil)
            }
            panel.delegate = nil
            panel.contentView = nil
            panel.close()
            if redock, let host {
                addSubview(host)
                if wasKey { window?.makeKeyAndOrderFront(nil) }
            }
        }

        private func resumeRevealedEditorFocus(in view: NSView) {
            if let mount = view as? NativeTerminalMountView {
                mount.resumePendingFocusAfterReveal()
                return
            }
            if let mount = view as? NativeEditorMountView {
                mount.resumePendingFocusAfterReveal()
                return
            }
            for child in view.subviews { resumeRevealedEditorFocus(in: child) }
        }

        private func assign(_ view: NSView, _ frame: NSRect) { if view.frame != frame { view.frame = frame } }
        private func resignOwnedResponder() { entries.values.forEach { resignResponder(in: $0.host) } }
        private func resignResponder(in host: NSView) {
            guard let window, let responder = window.firstResponder as? NSView,
                  responder === host || responder.isDescendant(of: host) else { return }
            if let text = responder as? any NSTextInputClient, text.hasMarkedText() { return }
            window.makeFirstResponder(nil)
        }
        func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
            if splitView === stackedSplit { return min(120, splitView.bounds.height * 0.5) }
            return horizontalMinimums.dividerRange(width: splitView.bounds.width, divider: splitView.dividerThickness).lowerBound
        }
        func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
            if splitView === stackedSplit {
                return max(0, splitView.bounds.height - min(120, splitView.bounds.height * 0.5) - splitView.dividerThickness)
            }
            return horizontalMinimums.dividerRange(width: splitView.bounds.width, divider: splitView.dividerThickness).upperBound
        }
        func splitViewDidResizeSubviews(_ notification: Notification) {
            guard !isLayingOut else { return }
            if notification.object as? NSSplitView === stackedSplit {
                let height = upperSlot.frame.height + lowerSlot.frame.height
                guard !stackedSplit.isHidden, height > 0 else { return }
                stackedFraction = upperSlot.frame.height / height
                needsLayout = true
                return
            }
            guard !split.isHidden else { return }
            let width = Double(panelSlot.frame.width)
            guard width.isFinite, width > 0, abs(width - preferredWidth) > 0.5 else { return }
            preferredWidth = width; lastWidth = width
            needsLayout = true
            let token = observationOwner
            DispatchQueue.main.async { [weak self] in
                guard let self, self.observationOwner == token else { return }
                self.widthChanged(width)
            }
        }
    }
}
