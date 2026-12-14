import AppKit
import FusionCore
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor final class RetainedWorkPanelTests: XCTestCase {
    func testChatAndEditorKeepUsefulWidthsAtBothDividerLimits() async throws {
        let workspace = WorkspaceStore()
        workspace.requestPreset(.chatCode)
        let primary = workspace.layout.workPanel.primaryPaneID
        let editor = try XCTUnwrap(workspace.layout.workPanel.selectedTabID)
        let container = NativePaneScrollView.PaneScrollContainer(workspace: workspace)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 700),
                              styleMask: [.borderless, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = container
        defer { window.orderOut(nil); _ = workspace.finishNativeClose() }

        for width: Double in [10, 1_190] {
            container.configure(workspace: workspace, preferredWidth: width)
            try await settle(container)
            let chat = try XCTUnwrap(container.paneHost(for: primary))
            let code = try XCTUnwrap(container.paneHost(for: editor))
            XCTAssertGreaterThanOrEqual(chat.frame.width, 350)
            XCTAssertGreaterThanOrEqual(code.frame.width, NativeIDELayout.minimumEditorWidth)
            XCTAssertEqual(container.workPanelTabBar.frame.width, code.frame.width, accuracy: 1)
        }

        let split = try XCTUnwrap(container.subviews.compactMap { $0 as? NSSplitView }
            .first { $0.isVertical && !$0.isHidden })
        let minimum = try XCTUnwrap(split.delegate?.splitView?(split, constrainMinCoordinate: 0, ofSubviewAt: 0))
        let maximum = try XCTUnwrap(split.delegate?.splitView?(split, constrainMaxCoordinate: split.bounds.width,
                                                             ofSubviewAt: 0))
        XCTAssertGreaterThanOrEqual(minimum, 350)
        let remaining = split.bounds.width - split.dividerThickness - maximum
        XCTAssertGreaterThanOrEqual(remaining, NativeIDELayout.minimumEditorWidth + 2 * Spectrum.Space.md)

        window.setContentSize(NSSize(width: 730, height: 700))
        try await settle(container)
        XCTAssertTrue(workspace.workPanelCompactMode)
        XCTAssertEqual(container.visiblePaneIDs.count, 1)

        window.setContentSize(NSSize(width: 1_200, height: 700))
        try await settle(container)
        XCTAssertFalse(workspace.workPanelCompactMode)
        XCTAssertEqual(container.visiblePaneIDs, [primary, editor])
    }

    func testPaneMenuResizeCommandsChangeHostedWidths() async throws {
        XCTAssertEqual(WorkspacePaneCommand.grow.shortcut, KeyboardShortcut("=", modifiers: [.control, .command]))
        XCTAssertEqual(WorkspacePaneCommand.shrink.shortcut, KeyboardShortcut("-", modifiers: [.control, .command]))
        let workspace = WorkspaceStore()
        workspace.requestPreset(.twoChats)
        let main = workspace.layout.workPanel.primaryPaneID
        let side = try XCTUnwrap(workspace.layout.workPanel.selectedTabID)
        workspace.focus(main)
        let container = NativePaneScrollView.PaneScrollContainer(workspace: workspace)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = container
        defer { window.orderOut(nil); _ = workspace.finishNativeClose() }
        try await settle(container)
        let mainHost = try XCTUnwrap(container.paneHost(for: main))
        let sideHost = try XCTUnwrap(container.paneHost(for: side))
        let mainWidth = mainHost.frame.width
        let sideWidth = sideHost.frame.width

        XCTAssertTrue(WorkspacePaneCommand.grow.isEnabled(in: workspace))
        WorkspacePaneCommand.grow.perform(in: workspace)
        try await settle(container)
        XCTAssertGreaterThan(mainHost.frame.width, mainWidth)
        XCTAssertLessThan(sideHost.frame.width, sideWidth)

        XCTAssertTrue(WorkspacePaneCommand.shrink.isEnabled(in: workspace))
        WorkspacePaneCommand.shrink.perform(in: workspace)
        try await settle(container)
        XCTAssertEqual(mainHost.frame.width, mainWidth, accuracy: 1)
        XCTAssertEqual(sideHost.frame.width, sideWidth, accuracy: 1)

        workspace.setWorkPanelCompactMode(true)
        XCTAssertFalse(WorkspacePaneCommand.grow.isEnabled(in: workspace))
    }

    func testPaneMenuAndTabContextMenuReorderVisibleTabsAroundPrimary() async throws {
        XCTAssertEqual(WorkspacePaneCommand.moveLeft.shortcut, KeyboardShortcut("[", modifiers: [.control, .command]))
        XCTAssertEqual(WorkspacePaneCommand.moveRight.shortcut, KeyboardShortcut("]", modifiers: [.control, .command]))
        let workspace = WorkspaceStore()
        workspace.requestPreset(.chatCode)
        let chat = workspace.layout.workPanel.primaryPaneID
        let code = try XCTUnwrap(workspace.layout.workPanel.selectedTabID)
        workspace.add(.terminal)
        let terminal = workspace.layout.focusedPaneID
        workspace.usePaneAsPrimary(code)
        workspace.toggleWorkbenchSplit(terminal)
        let container = NativePaneScrollView.PaneScrollContainer(workspace: workspace)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = container
        defer { window.orderOut(nil); _ = workspace.finishNativeClose() }
        try await settle(container)

        func tab(_ id: UUID) throws -> NSButton {
            let pane = try XCTUnwrap(workspace.layout.panes.first { $0.id == id })
            return try XCTUnwrap(descendants(container.workPanelTabBar).compactMap { $0 as? NSButton }.first {
                $0.title == workspace.workPanelLabel(for: pane) && !$0.isHidden
            })
        }

        XCTAssertLessThan(try tab(chat).frame.minX, try tab(terminal).frame.minX)
        XCTAssertTrue(WorkspacePaneCommand.moveLeft.isEnabled(in: workspace))
        XCTAssertFalse(WorkspacePaneCommand.moveRight.isEnabled(in: workspace))
        WorkspacePaneCommand.moveLeft.perform(in: workspace)
        try await settle(container)
        XCTAssertLessThan(try tab(terminal).frame.minX, try tab(chat).frame.minX)
        XCTAssertEqual(workspace.layout.workPanel.primaryPaneID, code)
        XCTAssertEqual(workspace.layout.workPanel.selectedTabID, chat)
        XCTAssertEqual(workspace.layout.splitPaneID, terminal)
        XCTAssertEqual(workspace.layout.focusedPaneID, terminal)

        let menu = try XCTUnwrap(tab(terminal).menu)
        let item = try XCTUnwrap(menu.item(withTitle: "Move Right"))
        XCTAssertTrue(item.isEnabled)
        menu.performActionForItem(at: menu.index(of: item))
        try await settle(container)
        XCTAssertLessThan(try tab(chat).frame.minX, try tab(terminal).frame.minX)

        WorkspacePaneCommand.moveLeft.perform(in: workspace)
        WorkspacePaneCommand.moveLeft.perform(in: workspace)
        try await settle(container)
        XCTAssertEqual(workspace.layout.workPanel.primaryPaneID, terminal)
        XCTAssertEqual(workspace.layout.workPanel.selectedTabID, chat)
        XCTAssertEqual(workspace.layout.splitPaneID, code)
        XCTAssertEqual(workspace.layout.focusedPaneID, terminal)
        XCTAssertEqual(container.visiblePaneIDs, [chat, code, terminal])
    }

    func testPaneMenuReorderAcrossPrimarySwapsSlotsAndPreservesFocus() async throws {
        let workspace = WorkspaceStore()
        workspace.requestPreset(.twoChats)
        let main = workspace.layout.workPanel.primaryPaneID
        let side = try XCTUnwrap(workspace.layout.workPanel.selectedTabID)
        workspace.focus(side)
        let original = workspace.layout
        let container = NativePaneScrollView.PaneScrollContainer(workspace: workspace)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = container
        defer { window.orderOut(nil); _ = workspace.finishNativeClose() }
        try await settle(container)
        let mainHost = try XCTUnwrap(container.paneHost(for: main))
        let sideHost = try XCTUnwrap(container.paneHost(for: side))
        XCTAssertLessThan(mainHost.frame.minX, sideHost.frame.minX)

        WorkspacePaneCommand.moveLeft.perform(in: workspace)
        try await settle(container)
        XCTAssertLessThan(sideHost.frame.minX, mainHost.frame.minX)
        XCTAssertEqual(workspace.layout.focusedPaneID, side)
        XCTAssertTrue(WorkspacePaneCommand.moveRight.isEnabled(in: workspace))

        WorkspacePaneCommand.moveRight.perform(in: workspace)
        try await settle(container)
        XCTAssertLessThan(mainHost.frame.minX, sideHost.frame.minX)
        XCTAssertEqual(workspace.layout, original)
    }

    func testWorkbenchArrangementsKeepSiblingHostsAndThreeDistinctFrames() async throws {
        for preset in [LayoutPreset.twoChats, .twoEditors, .chatCode] {
            let workspace = WorkspaceStore()
            workspace.requestPreset(preset)
            if preset == .chatCode { workspace.add(.terminal) }
            let container = NativePaneScrollView.PaneScrollContainer(workspace: workspace)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700),
                                  styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = container
            defer { window.orderOut(nil); _ = workspace.finishNativeClose() }
            let panes = workspace.layout.panes
            let primary = workspace.layout.workPanel.primaryPaneID
            let secondary = try XCTUnwrap(workspace.layout.workPanel.selectedTabID)
            if panes.count == 3 {
                let split = try XCTUnwrap(panes.first { $0.id != primary && $0.id != secondary })
                workspace.toggleWorkbenchSplit(split.id)
            }
            try await settle(container)
            let hosts = try Dictionary(uniqueKeysWithValues: panes.map {
                ($0.id, try XCTUnwrap(container.paneHost(for: $0.id)))
            })
            XCTAssertEqual(container.visiblePaneIDs, Set(hosts.keys))
            for a in panes { for b in panes where a.id != b.id {
                XCTAssertFalse(try XCTUnwrap(hosts[a.id]).frame.intersects(try XCTUnwrap(hosts[b.id]).frame))
            } }
            workspace.togglePaneMaximized(secondary)
            try await settle(container)
            XCTAssertEqual(container.visiblePaneIDs, [secondary])
            workspace.togglePaneMaximized(secondary)
            workspace.usePaneAsPrimary(secondary)
            try await settle(container)
            XCTAssertEqual(workspace.layout.workPanel.primaryPaneID, secondary)
            workspace.resizeWorkbenchPane(by: 1)
            try await settle(container)
            for (id, host) in hosts { XCTAssertTrue(container.paneHost(for: id) === host) }
            if let split = workspace.layout.splitPaneID {
                workspace.toggleWorkbenchSplit(split)
                try await settle(container)
                XCTAssertEqual(container.visiblePaneIDs.count, 2)
                XCTAssertTrue(container.paneHost(for: split) === hosts[split])
            }
        }
    }

    func testPopOutAndWindowCloseRedockSameEditorAndKeepSiblingHosts() async throws {
        let workspace = WorkspaceStore()
        workspace.projects = NativeProjectServices(profileID: LocalProfileID()).makeWindow()
        workspace.nativeCloseIsProtected = { true }
        workspace.requestPreset(.chatCode)
        let code = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .code }?.id)
        workspace.createNewFile(paneID: code)
        let buffer = try XCTUnwrap(workspace.projects?.editors.pane(paneID: code)?.selectedBuffer)
        try buffer.session.replaceText("Retain this fixture draft")
        workspace.add(.terminal)
        let container = NativePaneScrollView.PaneScrollContainer(workspace: workspace)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = container
        defer { window.orderOut(nil); _ = workspace.finishNativeClose() }
        try await settle(container)
        let hosts = try Dictionary(uniqueKeysWithValues: workspace.layout.panes.map {
            ($0.id, try XCTUnwrap(container.paneHost(for: $0.id)))
        })
        for pane in workspace.layout.panes {
            workspace.togglePanePopOut(pane.id)
            try await settle(container)
            let popOut = try XCTUnwrap(container.paneWindow(for: pane.id))
            XCTAssertTrue(hosts[pane.id]?.window === popOut)
            for (sibling, host) in hosts where sibling != pane.id {
                XCTAssertTrue(host.window === window)
            }
            let adjusted = try XCTUnwrap(WorkspacePaneFrame(x: 150, y: 160, width: 560, height: 420))
            popOut.setFrame(NSRect(x: adjusted.x, y: adjusted.y, width: adjusted.width, height: adjusted.height), display: false)
            try await settle(container)
            XCTAssertEqual(workspace.layout.poppedPanes[pane.id], adjusted)
            popOut.performClose(nil)
            try await settle(container)
            XCTAssertNil(container.paneWindow(for: pane.id))
            XCTAssertTrue(hosts[pane.id]?.window === window)
            XCTAssertTrue(workspace.projects?.editors.pane(paneID: code)?.selectedBuffer === buffer)
        }
        XCTAssertEqual(buffer.document.text, "Retain this fixture draft")
        XCTAssertTrue(buffer.session.undo())
    }

    func testPoppedPaneWithMarkedTextRefusesRedockAndWindowClose() async throws {
        let workspace = WorkspaceStore()
        workspace.requestPreset(.twoChats)
        let pane = try XCTUnwrap(workspace.layout.workTabs.first)
        let container = NativePaneScrollView.PaneScrollContainer(workspace: workspace)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = container
        defer { window.orderOut(nil); _ = workspace.finishNativeClose() }
        workspace.togglePanePopOut(pane.id)
        try await settle(container)
        let panel = try XCTUnwrap(container.paneWindow(for: pane.id))
        let origin = FixtureMarkedTextView(frame: NSRect(x: 10, y: 10, width: 160, height: 100))
        try XCTUnwrap(panel.contentView).addSubview(origin)
        XCTAssertTrue(panel.makeFirstResponder(origin))
        origin.fixtureHasMarkedText = true
        XCTAssertFalse(workspace.canInteractWithWorkPanel)
        panel.performClose(nil)
        try await settle(container)
        XCTAssertTrue(container.paneWindow(for: pane.id) === panel)
        XCTAssertTrue(panel.firstResponder === origin)
        origin.fixtureHasMarkedText = false
        panel.performClose(nil)
        try await settle(container)
        XCTAssertNil(container.paneWindow(for: pane.id))
    }

    func testNewTabPageHidesSelectedPaneWithoutRetiringItsEditorOrAdmittingFocus() async throws {
        let workspace = WorkspaceStore()
        workspace.projects = NativeProjectServices(profileID: LocalProfileID()).makeWindow()
        workspace.nativeCloseIsProtected = { true }
        workspace.requestPreset(.chatCode)
        let codeID = try XCTUnwrap(workspace.layout.workTabs.first(where: { $0.kind == .code })?.id)
        workspace.createNewFile(paneID: codeID)
        let buffer = try XCTUnwrap(workspace.projects?.editors.pane(paneID: codeID)?.selectedBuffer)
        try buffer.session.replaceText("Keep the retained draft")
        let container = NativePaneScrollView.PaneScrollContainer(workspace: workspace)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 650),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = container
        defer { window.orderOut(nil); _ = workspace.finishNativeClose() }
        try await settle(container)
        let host = try XCTUnwrap(container.paneHost(for: codeID))
        let editor = try XCTUnwrap(descendants(host).compactMap { $0 as? NativeEditorTextView }.first)

        container.workPanelTabBar.setNewTabVisible(true)
        try await settle(container)
        XCTAssertTrue(container.isNewTabPageVisible)
        XCTAssertTrue(host.isHidden)
        XCTAssertTrue(host.window === window)
        XCTAssertFalse(workspace.isPaneVisible(codeID))
        XCTAssertFalse(workspace.canChangeCodeCanvas(paneID: codeID))
        XCTAssertFalse(workspace.canPresentQuickOpen)
        XCTAssertFalse(window.firstResponder === editor)

        container.workPanelTabBar.setNewTabVisible(false)
        try await settle(container)
        XCTAssertFalse(container.isNewTabPageVisible)
        XCTAssertTrue(container.paneHost(for: codeID) === host)
        XCTAssertFalse(host.isHidden)
        XCTAssertTrue(workspace.isPaneVisible(codeID))
        XCTAssertEqual(buffer.document.text, "Keep the retained draft")
        XCTAssertTrue(buffer.session.undo())
    }

    func testTitlebarRequestOpensPageFromEmptySinglePaneWithoutChangingLayout() async throws {
        let workspace = WorkspaceStore()
        let before = workspace.layout
        let container = NativePaneScrollView.PaneScrollContainer(workspace: workspace)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 650),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = container
        defer { window.orderOut(nil); _ = workspace.finishNativeClose() }
        workspace.requestNewWorkTab()
        container.configure(workspace: workspace)
        try await settle(container)
        XCTAssertEqual(workspace.layout, before)
        XCTAssertTrue(container.isNewTabPageVisible)
        XCTAssertFalse(container.workPanelTabBar.isHidden)
        workspace.setNewTabPagePresented(false)
        try await settle(container)
        XCTAssertFalse(container.isNewTabPageVisible)
        XCTAssertEqual(workspace.layout, before)

        workspace.requestNewWorkTab()
        try await settle(container)
        XCTAssertTrue(container.isNewTabPageVisible)
        container.workPanelTabBar.setNewTabVisible(false)
        try await settle(container)
        XCTAssertFalse(container.isNewTabPageVisible)
        XCTAssertEqual(workspace.layout, before)
    }

    func testNewTabGitActionRevealsChangesInFirstCodePane() async throws {
        let workspace = WorkspaceStore()
        workspace.projects = NativeProjectServices(profileID: LocalProfileID()).makeWindow()
        workspace.requestPreset(.chat)
        XCTAssertTrue(workspace.layout.workTabs.isEmpty)
        let container = NativePaneScrollView.PaneScrollContainer(workspace: workspace)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 650),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = container
        defer { window.orderOut(nil); _ = workspace.finishNativeClose() }
        try await settle(container)
        container.workPanelTabBar.setNewTabVisible(true)
        try await settle(container)
        XCTAssertTrue(container.isNewTabPageVisible)

        workspace.openGitChangesFromNewTab()
        container.configure(workspace: workspace)
        try await settle(container)
        let code = try XCTUnwrap(workspace.layout.workTabs.first(where: { $0.kind == .code }))
        XCTAssertFalse(container.isNewTabPageVisible)
        XCTAssertTrue(workspace.isPaneVisible(code.id))
        XCTAssertEqual(workspace.workPanelLabel(for: code), "Git Changes")
    }

    func testExpandAndRestoreChangePanelWidthAtFixedWindowSize() async throws {
        let workspace = WorkspaceStore()
        workspace.requestPreset(.chatCode)
        let panel = try XCTUnwrap(workspace.layout.workPanel.selectedTabID)
        let container = NativePaneScrollView.PaneScrollContainer(workspace: workspace)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1250, height: 650),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = container
        defer { window.orderOut(nil); _ = workspace.finishNativeClose() }
        try await settle(container)
        let host = try XCTUnwrap(container.paneHost(for: panel))
        let original = host.frame.width
        let expand = try XCTUnwrap(container.workPanelTabBar.subviews.compactMap { $0 as? NSButton }
            .first { $0.accessibilityLabel() == "Expand work panel" })
        expand.performClick(nil)
        try await settle(container)
        XCTAssertGreaterThan(host.frame.width, original + 100)
        XCTAssertEqual(expand.accessibilityLabel(), "Restore work panel width")
        expand.performClick(nil)
        try await settle(container)
        XCTAssertEqual(host.frame.width, original, accuracy: 1)
    }

    func testWorkPanelTabStripEndsInSameSurfaceAsCardBody() throws {
        let workspace = WorkspaceStore()
        workspace.requestPreset(.twoEditors)
        let bar = NativeWorkPanelTabBar(workspace: workspace)
        bar.frame = NSRect(x: 0, y: 0, width: 400, height: NativeWorkPanelTabBar.chromeHeight)
        let window = NSWindow(contentRect: bar.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = bar
        defer { window.close() }
        bar.layoutSubtreeIfNeeded()
        let image = try XCTUnwrap(bar.bitmapImageRepForCachingDisplay(in: bar.bounds))
        bar.cacheDisplay(in: bar.bounds, to: image)
        let upper = try XCTUnwrap(image.colorAt(x: 200, y: 38)?.usingColorSpace(.deviceRGB))
        let edge = try XCTUnwrap(image.colorAt(x: 200, y: 39)?.usingColorSpace(.deviceRGB))
        XCTAssertEqual(upper.redComponent, edge.redComponent, accuracy: 0.01)
        XCTAssertEqual(upper.greenComponent, edge.greenComponent, accuracy: 0.01)
        XCTAssertEqual(upper.blueComponent, edge.blueComponent, accuracy: 0.01)
        let otherUpper = try XCTUnwrap(image.colorAt(x: 200, y: 1)?.usingColorSpace(.deviceRGB))
        let otherEdge = try XCTUnwrap(image.colorAt(x: 200, y: 0)?.usingColorSpace(.deviceRGB))
        XCTAssertEqual(otherUpper.redComponent, otherEdge.redComponent, accuracy: 0.01)
        XCTAssertEqual(otherUpper.greenComponent, otherEdge.greenComponent, accuracy: 0.01)
        XCTAssertEqual(otherUpper.blueComponent, otherEdge.blueComponent, accuracy: 0.01)
    }

    func testDefaultPanelProportionAndSavedWidthKeepSeparateOwnership() async throws {
        let workspace = WorkspaceStore()
        workspace.requestPreset(.twoEditors)
        let panelID = try XCTUnwrap(workspace.layout.workPanel.selectedTabID)
        let container = NativePaneScrollView.PaneScrollContainer(workspace: workspace)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 650),
                              styleMask: [.borderless, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = container
        defer { window.orderOut(nil); _ = workspace.finishNativeClose() }
        var savedWidths: [Double] = []
        container.configure(workspace: workspace, preferredWidth: 0, widthChanged: { savedWidths.append($0) })
        let minimumPanel = NativeIDELayout.minimumEditorWidth + 2 * Spectrum.Space.md
        for (width, expected): (CGFloat, CGFloat) in [(1200, 456), (1600, 520), (900, minimumPanel)] {
            window.setContentSize(NSSize(width: width, height: 650))
            try await settle(container)
            XCTAssertEqual(try XCTUnwrap(container.paneHost(for: panelID)).frame.width,
                           expected - 2 * Spectrum.Space.md, accuracy: 1)
        }
        XCTAssertTrue(savedWidths.isEmpty, "Default layout must not become a saved user resize")
        container.configure(workspace: workspace, preferredWidth: 440)
        try await settle(container)
        XCTAssertEqual(try XCTUnwrap(container.paneHost(for: panelID)).frame.width,
                       440 - 2 * Spectrum.Space.md, accuracy: 1)
        window.setContentSize(NSSize(width: 1400, height: 650))
        try await settle(container)
        XCTAssertEqual(try XCTUnwrap(container.paneHost(for: panelID)).frame.width,
                       440 - 2 * Spectrum.Space.md, accuracy: 1)
        XCTAssertTrue(savedWidths.isEmpty)
    }

    func testNativeHostRetainsEditorAcrossTabsRolesCollapseAndResize() async throws {
        let workspace = WorkspaceStore()
        workspace.projects = NativeProjectServices(profileID: LocalProfileID()).makeWindow()
        workspace.nativeCloseIsProtected = { true }
        workspace.requestPreset(.code)
        let first = workspace.layout.focusedPaneID
        workspace.createNewFile(paneID: first)
        let buffer = try XCTUnwrap(workspace.projects?.editors.pane(paneID: first)?.selectedBuffer)
        workspace.add(.code)
        let second = workspace.layout.focusedPaneID
        let container = NativePaneScrollView.PaneScrollContainer(workspace: workspace)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 650),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = container
        defer { window.orderOut(nil); _ = workspace.finishNativeClose() }
        try await settle(container)
        let firstHost = try XCTUnwrap(container.paneHost(for: first))
        let native = try XCTUnwrap(descendants(firstHost).compactMap { $0 as? NativeEditorTextView }.first)
        try buffer.session.replaceText("retained code")
        try buffer.session.select(range: NSRange(location: 2, length: 4))
        for width in [1000, 560, 760, 1512] {
            workspace.usePaneAsPrimary(second)
            workspace.selectWorkTab(id: first)
            window.setContentSize(NSSize(width: width, height: 650))
            container.configure(workspace: workspace)
            try await settle(container)
            XCTAssertTrue(container.paneHost(for: first) === firstHost)
            XCTAssertTrue(descendants(firstHost).contains { $0 === native })
            XCTAssertTrue(firstHost.window === window)
            XCTAssertEqual(firstHost.layer?.cornerRadius, Spectrum.Radius.panel)
            XCTAssertEqual(firstHost.layer?.maskedCorners, [.layerMinXMinYCorner, .layerMaxXMinYCorner])
            XCTAssertLessThanOrEqual(container.visiblePaneIDs.count, 2)
            XCTAssertTrue(window.firstResponder === native, "Selected editor must acquire native focus")
            workspace.setPanelCollapsed(true)
            container.configure(workspace: workspace)
            try await settle(container)
            XCTAssertTrue(firstHost.isHidden)
            XCTAssertTrue(firstHost.window === window)
            XCTAssertFalse(buffer.session.canShowFind)
            XCTAssertFalse(window.firstResponder === native)
            workspace.setPanelCollapsed(false)
            workspace.selectWorkTab(id: first)
            container.configure(workspace: workspace)
            try await settle(container)
            XCTAssertTrue(window.firstResponder === native, "Revealed retained editor must reacquire focus")
            workspace.usePaneAsPrimary(first)
            container.configure(workspace: workspace)
            try await settle(container)
            XCTAssertTrue(container.paneHost(for: first) === firstHost)
            XCTAssertEqual(firstHost.layer?.cornerRadius, 0)
        }
        workspace.destination = .memory
        container.configure(workspace: workspace)
        try await settle(container)
        XCTAssertTrue(container.visiblePaneIDs.isEmpty)
        XCTAssertTrue(container.paneHost(for: first) === firstHost)
        workspace.destination = .code
        container.configure(workspace: workspace)
        try await settle(container)
        XCTAssertTrue(container.paneHost(for: first) === firstHost)
        XCTAssertEqual(buffer.document.text, "retained code")
        XCTAssertEqual(buffer.session.selectedRange, NSRange(location: 2, length: 4))
        XCTAssertTrue(buffer.session.undo())
        XCTAssertEqual(buffer.document.text, "")
        XCTAssertEqual(container.retainedPaneCount, workspace.layout.panes.count)
        workspace.add(.code)
        container.configure(workspace: workspace)
        try await settle(container)
        XCTAssertTrue(container.paneHost(for: first) === firstHost)
        XCTAssertEqual(container.retainedPaneCount, 3)
    }

    func testHiddenDirtyTabCloseCancellationRetainsHostUntilConfirmedRemoval() async throws {
        let workspace = WorkspaceStore()
        workspace.projects = NativeProjectServices(profileID: LocalProfileID()).makeWindow()
        workspace.nativeCloseIsProtected = { true }
        workspace.requestPreset(.code)
        workspace.add(.code)
        let dirtyID = workspace.layout.focusedPaneID
        workspace.createNewFile(paneID: dirtyID)
        let buffer = try XCTUnwrap(workspace.projects?.editors.pane(paneID: dirtyID)?.selectedBuffer)
        try buffer.session.replaceText("keep until reviewed")
        workspace.add(.code)
        let container = NativePaneScrollView.PaneScrollContainer(workspace: workspace)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 650), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = container
        defer { window.orderOut(nil); _ = workspace.finishNativeClose() }
        try await settle(container)
        let host = try XCTUnwrap(container.paneHost(for: dirtyID))
        XCTAssertTrue(host.isHidden)
        container.workPanelTabBar.setNewTabVisible(true)
        try await settle(container)
        XCTAssertTrue(container.isNewTabPageVisible)
        workspace.requestClose(dirtyID)
        let confirmation = try XCTUnwrap(workspace.pendingChange)
        workspace.cancelPendingChange(id: confirmation.id)
        container.configure(workspace: workspace)
        try await settle(container)
        XCTAssertTrue(container.paneHost(for: dirtyID) === host)
        XCTAssertFalse(buffer.session.isClosed)
        XCTAssertEqual(buffer.document.text, "keep until reviewed")
        workspace.requestClose(dirtyID)
        workspace.confirmPendingChange(id: try XCTUnwrap(workspace.pendingChange?.id))
        container.configure(workspace: workspace)
        try await settle(container)
        XCTAssertNil(container.paneHost(for: dirtyID))
        XCTAssertNil(host.window)
        XCTAssertTrue(buffer.session.isClosed)
        XCTAssertEqual(container.retainedPaneCount, 2)
        container.workPanelTabBar.setNewTabVisible(true)
        try await settle(container)
        XCTAssertTrue(container.isNewTabPageVisible, "Removing a suggested file must leave New Tab usable")
    }

    func testHiddenSideChatFinishesWithoutLosingHostDraftOrThread() async throws {
        let runtime = RetainedPanelRuntime()
        let owner = LocalProfileID()
        let library = NativeChatLibraryService(ownerID: owner, profile: RetainedPanelProfile(owner: owner), storage: NativeChatThreadMemoryStorage())
        await library.load()
        _ = try await library.createThread()
        let workspace = WorkspaceStore(makeChatRuntime: { runtime })
        workspace.bindChatLibrary(library)
        workspace.add(.chat)
        let sideID = workspace.layout.focusedPaneID
        let chat = try XCTUnwrap(workspace.chatStore(for: sideID))
        let threadID = chat.selectedThreadID
        let container = NativePaneScrollView.PaneScrollContainer(workspace: workspace, chats: library, models: NativeModelConnectionStore(),
            chatModels: NativeChatModelSelectionStore(), codex: NativeCodexSubscriptionStore(), claude: NativeClaudeSubscriptionStore())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 650), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = container
        defer { window.orderOut(nil); _ = workspace.finishNativeClose() }
        try await settle(container)
        let host = try XCTUnwrap(container.paneHost(for: sideID))
        chat.draft = "synthetic request"
        XCTAssertTrue(chat.send())
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertTrue(chat.isRunning)
        chat.draft = "next draft remains"
        workspace.add(.code)
        container.configure(workspace: workspace)
        try await settle(container)
        XCTAssertTrue(host.isHidden)
        XCTAssertTrue(host.window === window)
        runtime.finish()
        for _ in 0..<100 { if !chat.isRunning { break }; try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(chat.isRunning)
        XCTAssertEqual(chat.messages.last?.content, "Synthetic completion")
        XCTAssertEqual(chat.draft, "next draft remains")
        XCTAssertEqual(chat.selectedThreadID, threadID)
        workspace.selectWorkTab(id: sideID)
        container.configure(workspace: workspace)
        try await settle(container)
        XCTAssertTrue(container.paneHost(for: sideID) === host)
        XCTAssertFalse(host.isHidden)
        XCTAssertEqual(chat.draft, "next draft remains")
    }

    func testInitiallyHiddenSideChatCannotInterceptRestoredCodeContent() async throws {
        let owner = LocalProfileID()
        let library = NativeChatLibraryService(ownerID: owner, profile: RetainedPanelProfile(owner: owner), storage: NativeChatThreadMemoryStorage())
        await library.load(); _ = try await library.createThread()
        let workspace = WorkspaceStore(makeChatRuntime: { RetainedPanelRuntime() })
        workspace.bindChatLibrary(library)
        workspace.projects = NativeProjectServices(profileID: owner).makeWindow()
        workspace.nativeCloseIsProtected = { true }
        workspace.requestPreset(.chatCode)
        let code = try XCTUnwrap(workspace.layout.workTabs.first(where: { $0.kind == .code })?.id)
        workspace.add(.chat)
        let side = workspace.layout.focusedPaneID
        // Restore with Code selected before any native root has ever appeared.
        workspace.selectWorkTab(id: code)
        let container = NativePaneScrollView.PaneScrollContainer(workspace: workspace, chats: library, models: NativeModelConnectionStore(),
            chatModels: NativeChatModelSelectionStore(), codex: NativeCodexSubscriptionStore(), claude: NativeClaudeSubscriptionStore())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 750), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let root = try XCTUnwrap(window.contentView)
        container.frame = NSRect(x: 180, y: 30, width: 1000, height: 36)
        root.addSubview(container)
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); _ = workspace.finishNativeClose() }
        try await settle(container)
        container.setFrameSize(NSSize(width: 1000, height: 650))
        try await settle(container)
        let codeHost = try XCTUnwrap(container.paneHost(for: code))
        let sideHost = try XCTUnwrap(container.paneHost(for: side))
        XCTAssertTrue(sideHost.isHidden)
        // A restored hidden root can receive its initial frame before the window
        // has a usable height. It must remain input-inert until first reveal.
        XCTAssertEqual(sideHost.frame.height, 0)
        func verifyCodeHits() throws {
            for local in [NSPoint(x: 40, y: 90), NSPoint(x: 120, y: 160), NSPoint(x: 250, y: 250)] {
                let point = codeHost.convert(local, to: root)
                if let parent = sideHost.superview {
                    XCTAssertNil(sideHost.hitTest(parent.convert(point, from: root)), "Hidden root must not claim input")
                }
                let hit = try XCTUnwrap(root.hitTest(point))
                XCTAssertTrue(hit === codeHost || hit.isDescendant(of: codeHost),
                              "Visible Code content must receive clicks, got \(type(of: hit)); code=\(codeHost.frame) sideHidden=\(sideHost.isHidden)")
            }
        }
        try verifyCodeHits()
        workspace.selectWorkTab(id: side); container.configure(workspace: workspace)
        try await settle(container)
        workspace.selectWorkTab(id: code); container.configure(workspace: workspace)
        try await settle(container)
        try verifyCodeHits()
        workspace.requestClose(side); container.configure(workspace: workspace)
        try await settle(container)
        try verifyCodeHits()
    }

    func testFocusedSideChatComposerHandsKeyboardBackToRetainedEditor() async throws {
        let owner = LocalProfileID()
        let library = NativeChatLibraryService(ownerID: owner, profile: RetainedPanelProfile(owner: owner), storage: NativeChatThreadMemoryStorage())
        await library.load(); _ = try await library.createThread()
        let workspace = WorkspaceStore(makeChatRuntime: { RetainedPanelRuntime() })
        workspace.bindChatLibrary(library)
        workspace.projects = NativeProjectServices(profileID: owner).makeWindow()
        workspace.nativeCloseIsProtected = { true }
        workspace.requestPreset(.chatCode)
        let code = try XCTUnwrap(workspace.layout.workTabs.first(where: { $0.kind == .code })?.id)
        workspace.focus(code); workspace.createNewFile(paneID: code)
        let buffer = try XCTUnwrap(workspace.projects?.editors.pane(paneID: code)?.selectedBuffer)
        workspace.add(.chat)
        let side = workspace.layout.focusedPaneID
        let chat = try XCTUnwrap(workspace.chatStore(for: side))
        chat.draft = "side chat typing"
        let container = NativePaneScrollView.PaneScrollContainer(workspace: workspace, chats: library, models: NativeModelConnectionStore(),
            chatModels: NativeChatModelSelectionStore(), codex: NativeCodexSubscriptionStore(), claude: NativeClaudeSubscriptionStore())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 650), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = container
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); _ = workspace.finishNativeClose() }
        try await settle(container)
        let sideHost = try XCTUnwrap(container.paneHost(for: side))
        let composer = try XCTUnwrap(descendants(sideHost).compactMap { $0 as? NSTextView }.first { $0.isEditable && $0.string == "side chat typing" })
        let native = try XCTUnwrap(descendants(try XCTUnwrap(container.paneHost(for: code))).compactMap { $0 as? NativeEditorTextView }.first)
        for _ in 0..<3 {
            workspace.selectWorkTab(id: side); container.configure(workspace: workspace)
            try await settle(container)
            XCTAssertTrue(window.makeFirstResponder(composer))
            composer.insertText("!", replacementRange: NSRange(location: (composer.string as NSString).length, length: 0))
            try await settle(container)
            XCTAssertTrue(window.firstResponder === composer)
            let tabBar = container.workPanelTabBar
            // Code is the first real work tab. Resolve its native hit target,
            // then drive the same AppKit press/release route as a user click.
            // Accessibility presses would bypass retained-pane hit testing.
            let localPoint = NSPoint(x: 32, y: tabBar.bounds.midY)
            let target = try XCTUnwrap(container.hitTest(tabBar.convert(localPoint, to: container.superview)))
            let button = try XCTUnwrap(target as? NSButton)
            XCTAssertTrue(button.isDescendant(of: tabBar))
            button.performClick(nil)
            XCTAssertEqual(workspace.layout.workPanel.selectedTabID, code, "Native Code tab action must execute")
            container.configure(workspace: workspace)
            try await settle(container)
            XCTAssertTrue(window.firstResponder === native, "Outgoing composer must not leave focus on the window")
            native.insertText("x", replacementRange: NSRange(location: (native.string as NSString).length, length: 0))
            native.undoManager?.undo()
            XCTAssertEqual(buffer.document.text, "")
        }
    }

    func testWrappedEditorResizeConstrainsHorizontalOffsetWithoutResettingVerticalScroll() async throws {
        let session = NativeEditorSession(document: EditorDocument(baseline: try EditorTextCodec.decode(Data((0..<80).map { "Retained work-panel edit line \($0). Keep this second line unchanged." }.joined(separator: "\n").utf8))))
        defer { session.dispose() }
        let host = NativeEditorMountView(frame: NSRect(x: 0, y: 0, width: 900, height: 350))
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; host.bind(session)
        defer { window.orderOut(nil) }
        try await settle(host)
        let native = try XCTUnwrap(descendants(host).compactMap { $0 as? NativeEditorTextView }.first)
        let scroll = try XCTUnwrap(native.enclosingScrollView)
        let caret = NSRange(location: (native.string as NSString).length, length: 0)
        native.setSelectedRange(caret); native.scrollRangeToVisible(caret)
        try await settle(host)
        let verticalPosition = scroll.contentView.bounds.minY
        // Reproduce a stale caret-induced horizontal pan without moving Y.
        scroll.contentView.scroll(to: NSPoint(x: 0, y: verticalPosition))
        session.resize(attachmentID: host.attachmentID, to: host.bounds.size)
        XCTAssertEqual(scroll.contentView.bounds.minY, verticalPosition, accuracy: 0.5)
        for width in [300, 560, 280, 900] {
            window.setContentSize(NSSize(width: width, height: 350))
            try await settle(host)
            native.setSelectedRange(NSRange(location: 30, length: 0))
            native.scrollRangeToVisible(NSRange(location: 30, length: 0))
            try await settle(host)
            let clip = scroll.contentView
            XCTAssertEqual(clip.bounds.minX, clip.constrainBoundsRect(clip.bounds).minX, accuracy: 0.5)
            let start = native.convert(native.textContainerOrigin, to: scroll)
            XCTAssertGreaterThanOrEqual(start.x, scroll.verticalRulerView!.frame.maxX, "Wrapped content must not disappear underneath the gutter")
        }
    }

    func testQueuedFocusRejectsOldSessionWindowAndRevokedRequest() async throws {
        let first = NativeEditorSession(document: EditorDocument(baseline: try EditorTextCodec.decode(Data("first".utf8))))
        let second = NativeEditorSession(document: EditorDocument(baseline: try EditorTextCodec.decode(Data("second".utf8))))
        defer { first.dispose(); second.dispose() }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        let other = NSWindow(contentRect: window.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; other.isReleasedWhenClosed = false
        defer { window.orderOut(nil); other.orderOut(nil) }
        let host = NativeEditorMountView(frame: window.contentView!.bounds)
        window.contentView!.addSubview(host)
        let request = UUID()
        host.bind(first, focusRequestID: request)
        host.bind(second, focusRequestID: request)
        try await Task.sleep(for: .milliseconds(30))
        let native = try XCTUnwrap(descendants(host).compactMap { $0 as? NativeEditorTextView }.first)
        XCTAssertEqual(native.string, "second")
        XCTAssertTrue(window.firstResponder === native)
        window.makeFirstResponder(nil)
        var admitted = true
        host.bind(second, focusRequestID: UUID(), isFocusRequestCurrent: { _ in admitted })
        admitted = false
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertFalse(window.firstResponder === native)
        host.bind(second, focusRequestID: UUID())
        host.removeFromSuperview()
        other.contentView!.addSubview(host)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertFalse(other.firstResponder === native, "An old-window request cannot transfer to another window")
    }

    func testHiddenNativeEditorRejectsLateFocusAndFind() throws {
        let session = NativeEditorSession(document: EditorDocument(baseline: try EditorTextCodec.decode(Data("hello".utf8))))
        defer { session.dispose() }
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let host = NativeEditorMountView(frame: container.bounds)
        container.addSubview(host)
        let window = NSWindow(contentRect: container.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = container
        defer { window.orderOut(nil) }
        host.bind(session)
        XCTAssertTrue(session.focus(attachmentID: host.attachmentID, requestID: UUID()))
        container.isHidden = true
        XCTAssertFalse(session.focus(attachmentID: host.attachmentID, requestID: UUID()))
        XCTAssertFalse(session.canShowFind)
        XCTAssertFalse(session.showFind())
        let native = try XCTUnwrap(descendants(host).compactMap { $0 as? NativeEditorTextView }.first)
        window.makeFirstResponder(nil)
        XCTAssertFalse(native.becomeFirstResponder())
        _ = window.makeFirstResponder(native)
        // NSWindow may return true after choosing its fallback responder.
        XCTAssertFalse(window.firstResponder === native)
    }

    private func settle(_ view: NSView) async throws {
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        view.layoutSubtreeIfNeeded()
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
}

private actor RetainedPanelProfile: NativeDeviceProfileProviding {
    let owner: LocalProfileID
    var sequence: UInt64 = 0
    init(owner: LocalProfileID) { self.owner = owner }
    func bootstrap() -> LocalProfileID { owner }
    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        sequence += 1; return try NativeChatMutationID(sequence: sequence)
    }
}

private final class RetainedPanelRuntime: LegacyPreparedTestRuntime, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation?
    func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { stream in
            lock.lock(); continuation = stream; lock.unlock()
        }
    }
    func finish() {
        lock.lock(); let stream = continuation; continuation = nil; lock.unlock()
        stream?.yield(.completed(text: "Synthetic completion", finishReason: "stop", usage: nil))
        stream?.finish()
    }
    func cancel(requestID: String) async { finish() }
}

@MainActor private final class FixtureMarkedTextView: NSTextView {
    var fixtureHasMarkedText = false
    override func hasMarkedText() -> Bool { fixtureHasMarkedText }
}
