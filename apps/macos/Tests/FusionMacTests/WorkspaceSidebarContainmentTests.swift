import AppKit
import ApplicationServices
import FusionCore
import SwiftUI
import XCTest
@testable import FusionMac

/// The full split view, not a sidebar-only or Galaxy-only approximation.
@MainActor final class WorkspaceSidebarContainmentTests: XCTestCase {
    func testSidebarReloadDuringAXChildrenReadPublishesLatestRowsOnNextTurn() async throws {
        let original = try NativeChatThreadRecord(title: "Original chat")
        let discarded = try NativeChatThreadRecord(title: "Intermediate chat")
        let latest = try NativeChatThreadRecord(title: "Latest chat")
        let updates = SidebarRowUpdates()
        updates.schedule(SidebarRows(threads: [original]))
        await nextMainQueueTurn()

        let reader = SidebarReloadAXView()
        reader.readChildren = {
            updates.schedule(SidebarRows(threads: [discarded]))
            updates.schedule(SidebarRows(threads: [latest]))
            return updates.displayed.threads.map { thread in
                let child = NSAccessibilityElement()
                child.setAccessibilityLabel(thread.title)
                return child
            }
        }
        let children = try XCTUnwrap(reader.accessibilityChildren() as? [NSAccessibilityElement])
        XCTAssertEqual(children.map { $0.accessibilityLabel() }, ["Original chat"])
        XCTAssertEqual(updates.displayed.threads.map(\.id), [original.id])
        await nextMainQueueTurn()
        XCTAssertEqual(updates.displayed.threads.map(\.id), [latest.id])
    }

    func testHostedSidebarPublishesRenameDuringAXTraversal() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        try await exercise(size: .init(width: 1000, height: 600), banner: false,
                           destinations: [.chat], projectCount: 1, reloadDuringAX: true)
    }

    func testOffscreenChatRevealsThroughAccessibilityAction() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        try await exercise(size: .init(width: 1000, height: 600), banner: false,
                           destinations: [.chat], projectCount: 50, testOffscreenAX: true)
    }

    func testSidebarToggleWithReduceMotionForcedOn() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        XCTAssertNil(FusionMotion.animation(entering: true, reduceMotion: true))
        XCTAssertNil(FusionMotion.animation(entering: false, reduceMotion: true))
        try await exercise(size: .init(width: 1000, height: 600), banner: false,
                           destinations: [.chat], projectCount: 1, forceReduceMotion: true)
    }

    private func nextMainQueueTurn() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    func testWholeRootAt1000By600KeepsSidebarHeaderFooterAndFirstProjectReachable() async throws {
        for banner in [false, true] { try await exercise(size: .init(width: 1000, height: 600), banner: banner, destinations: [.chat]) }
    }

    func testEveryDestinationAtNarrowNormalAndTallSizes() async throws {
        for size in [NSSize(width: 900, height: 600), .init(width: 1280, height: 820), .init(width: 1000, height: 1100)] {
            try await exercise(size: size, banner: true, destinations: [.chat, .code, .browser, .memory])
        }
    }

    func testProjectChatIndentAlignsTitleAndFillWhileUngroupedChatStaysFlush() async throws {
        try await exercise(size: .init(width: 1000, height: 600), banner: false,
                           destinations: [.chat], selectedGeometry: true, projectCount: 1)
    }

    func testWholeWindowTitlebarUsesRailWindowBackgroundAcrossSidebarChatAndPanel() async throws {
        for appearance: NSAppearance.Name in [.darkAqua, .aqua] {
            for panelOpen in [false, true] {
                try await exercise(size: .init(width: 1280, height: 820), banner: false,
                                   destinations: [.chat], titlebarAppearance: appearance,
                                   titlebarPanelOpen: panelOpen)
            }
        }
    }

    func testWholeWindowTitlebarUsesRailWindowBackgroundAfterEnteringFullScreen() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        try await exercise(size: .init(width: 1280, height: 820), banner: false,
                           destinations: [.chat], titlebarAppearance: .aqua,
                           titlebarFullScreen: true)
    }

    func testWholeWindowTitlebarUsesRailWindowBackgroundAfterEnteringDarkFullScreen() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        try await exercise(size: .init(width: 1280, height: 820), banner: false,
                           destinations: [.chat], titlebarAppearance: .darkAqua,
                           titlebarFullScreen: true)
    }

    private func exercise(size: NSSize, banner: Bool, destinations: [NavigationDestination],
                          selectedGeometry: Bool = false,
                          projectCount: Int = 12,
                          titlebarAppearance: NSAppearance.Name? = nil,
                          titlebarPanelOpen: Bool = false,
                          titlebarFullScreen: Bool = false,
                          reloadDuringAX: Bool = false,
                          testOffscreenAX: Bool = false,
                          forceReduceMotion: Bool = false) async throws {
        let owner = LocalProfileID(), suite = "FusionSidebar261-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data(#"{"version":1,"provider":"codex","models":{}}"#.utf8), forKey: NativeChatModelSelectionStore.preferencesKey)
        let library = NativeChatLibraryService(ownerID: owner, profile: Sidebar261Profile(owner), storage: NativeChatThreadMemoryStorage())
        await library.load()
        for project in 0..<projectCount {
            let reference = try XCTUnwrap(NativeChatProjectReference.forFolder(URL(fileURLWithPath: "/private/tmp/FusionSidebar261/project-\(project)"), displayName: String(format: "Synthetic project %02d", project)))
            for chat in 0..<3 {
                let thread = try await library.createThread(project: reference)
                let title = selectedGeometry
                    ? String(repeating: "A long nested project conversation ", count: 8) + "\(project)-\(chat)"
                    : "Synthetic \(project)-\(chat)"
                _ = try await library.rename(threadID: thread.id, expectedRevision: thread.revision, title: title)
            }
        }
        var unassignedThread: NativeChatThreadRecord?
        if selectedGeometry { unassignedThread = try await library.createThread() }
        let presentation = WorkspacePresentationCoordinator(ownerID: owner, storage: Sidebar261PresentationStorage())
        await presentation.load()
        let workspace = WorkspaceStore(agentApprovalSettings: NativeAgentApprovalSettings(defaults: defaults),
            presentationSession: banner ? presentation.claim(sceneID: nil) : nil)
        workspace.bindChatLibrary(library)
        if titlebarPanelOpen { workspace.requestPreset(.chatCode) }
        let selectedThread = selectedGeometry ? try XCTUnwrap(workspace.recentChats.first { $0.project != nil }) : nil
        if let selectedThread { workspace.selectChat(threadID: selectedThread.id) }
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("FusionSidebar261-\(UUID())")
        let projects = NativeProjectServices(profileID: owner, projectStorage: ProjectGrantStorage(rootURL: root, budget: ProjectResourceBudget()))
        let models = NativeModelConnectionStore(preferences: Sidebar261Preferences(), vault: Sidebar261Vault())
        let selection = NativeChatModelSelectionStore(defaults: defaults)
        let codex = NativeCodexSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false })
        let claude = NativeClaudeSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false })
        let quit = NativeQuitCoordinator(present: { _, decide in decide(.cancel) })
        let frames = Sidebar261Frames()
        let host = NSHostingView(rootView: WorkspaceRootView(workspace: workspace)
            .environment(projects).environment(library).environment(models).environment(selection)
            .environment(codex).environment(claude).environment(NativeConnectionStore())
            .environment(NativeDeviceServices(rootURL: root)).environment(quit).defaultAppStorage(defaults)
            .environment(\.fusionMotionDisabled, forceReduceMotion)
            .overlayPreferenceValue(SidebarLayoutBounds.self) { anchors in
                GeometryReader { proxy in
                    let measured = anchors.mapValues { proxy[$0] }
                    Color.clear.onAppear { frames.values = measured }
                        .onChange(of: measured) { _, value in frames.values = value }
                }.allowsHitTesting(false)
            }
            .frame(width: titlebarFullScreen ? nil : size.width,
                   height: titlebarFullScreen ? nil : size.height))
        host.sizingOptions = []
        let window = NSWindow(contentRect: .init(origin: .init(x: 40, y: 40), size: size), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Fusion 261 whole-root sidebar — synthetic data only"
        if let titlebarAppearance { window.appearance = NSAppearance(named: titlebarAppearance) }
        if titlebarFullScreen {
            window.toolbar = NSToolbar(identifier: "Fusion titlebar full-screen fixture")
        }
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer {
            if window.styleMask.contains(.fullScreen) { window.toggleFullScreen(nil) }
            window.orderOut(nil); window.delegate = nil; window.close()
        }
        addTeardownBlock { @MainActor in
            if let drain = workspace.finishNativeClose() { _ = await drain.value }
            await workspace.finishClosedWindowCleanup()
        }
        if titlebarFullScreen {
            window.collectionBehavior.insert(.fullScreenPrimary)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(200))
            let entered = XCTNSNotificationExpectation(name: NSWindow.didEnterFullScreenNotification,
                                                       object: window)
            window.toggleFullScreen(nil)
            await fulfillment(of: [entered], timeout: 10)
            XCTAssertTrue(window.styleMask.contains(.fullScreen), "Hosted window did not enter full screen")
            window.contentView?.superview?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(300))
        }
        for destination in destinations {
            workspace.select(destination)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(200))
            host.layoutSubtreeIfNeeded()
            if let titlebarAppearance {
                let frame = try XCTUnwrap(window.contentView?.superview)
                let bitmap = try XCTUnwrap(frame.bitmapImageRepForCachingDisplay(in: frame.bounds))
                frame.cacheDisplay(in: frame.bounds, to: bitmap)
                let titlebarHeight = window.frame.height - window.contentLayoutRect.maxY
                func assertNativeRail(_ target: NSWindow) throws {
                    var actual: NSColor?, expected: NSColor?
                    target.effectiveAppearance.performAsCurrentDrawingAppearance {
                        actual = target.backgroundColor.usingColorSpace(.sRGB)
                        expected = Spectrum.nativeRail.usingColorSpace(.sRGB)
                    }
                    let color = try XCTUnwrap(actual), rail = try XCTUnwrap(expected)
                    XCTAssertEqual(color.redComponent, rail.redComponent, accuracy: 0.01)
                    XCTAssertEqual(color.greenComponent, rail.greenComponent, accuracy: 0.01)
                    XCTAssertEqual(color.blueComponent, rail.blueComponent, accuracy: 0.01)
                }
                if let path = ProcessInfo.processInfo.environment["FUSION_TITLEBAR292_CAPTURES"],
                   DisposableTestRoot.isCapturePath(path, prefix: "fusion-titlebar292-") {
                    let directory = URL(fileURLWithPath: path, isDirectory: true)
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to:
                        directory.appendingPathComponent("titlebar-\(titlebarAppearance.rawValue)-panel\(titlebarPanelOpen).png"))
                }
                if titlebarFullScreen {
                    XCTAssertTrue(window.styleMask.contains(.fullScreen))
                    try assertNativeRail(window)
                    if let chrome = window.standardWindowButton(.closeButton)?.window, chrome !== window,
                       chrome.isVisible {
                        XCTAssertEqual(chrome.frame.width, window.frame.width, accuracy: 1,
                            "The native full-screen toolbar must span the workspace")
                        // NSToolbarFullScreenWindow reports a clear background even when assigned
                        // an opaque color; rendered composition is checked on the installed app.
                    }
                } else {
                    XCTAssertGreaterThan(titlebarHeight, 10)
                    XCTAssertFalse(window.styleMask.contains(.fullSizeContentView))
                    // NSView.cacheDisplay omits the WindowServer's transparent-titlebar composition.
                    try assertNativeRail(window)
                }
            }
            if titlebarFullScreen { return }
            // Editor recovery banners were explicitly removed; the full root must stay usable.
            let viewport = CGRect(origin: .zero, size: size)
            if let directory = ProcessInfo.processInfo.environment["FUSION_SIDEBAR261_CAPTURES"], DisposableTestRoot.isCapturePath(directory, prefix: "fusion-sidebar261-") {
                let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: image)
                try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
                try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: directory).appendingPathComponent("sidebar-\(Int(size.width))-\(Int(size.height))-\(destination)-banner\(banner).png"))
            }
            for name in ["header", "footer"] {
                let frame = try XCTUnwrap(frames.values[name], "Missing sidebar \(name) bounds")
                print("SIDEBAR261-FRAME \(size) \(banner) \(destination): \(name) \(frame) viewport \(viewport)")
                XCTAssertGreaterThan(frame.height, 0)
                XCTAssertTrue(viewport.insetBy(dx: -2, dy: -2).contains(frame), "\(name) clipped at \(size), \(destination), banner=\(banner)")
            }
            if let selectedThread {
                let fill = try XCTUnwrap(frames.values["chatFill:" + selectedThread.id.uuidString])
                let title = try XCTUnwrap(frames.values["chatTitle:" + selectedThread.id.uuidString])
                let groupID = try XCTUnwrap(selectedThread.project?.key)
                let parent = try XCTUnwrap(frames.values["project:" + groupID])
                XCTAssertEqual(fill.height, Spectrum.Metric.sidebarRow, accuracy: 1)
                XCTAssertEqual(title.minX - fill.minX, Spectrum.Space.sm, accuracy: 2)
                XCTAssertEqual(fill.minX - parent.minX, 22, accuracy: 2)
                // Project title starts after its 8pt row inset, 14pt icon, and 8pt gap.
                XCTAssertEqual(title.minX - parent.minX, Spectrum.Space.sm + 14 + Spectrum.Space.sm,
                               accuracy: 2)
                XCTAssertLessThanOrEqual(title.maxX, fill.maxX - Spectrum.Metric.control + 2,
                                         "A long project chat title must truncate before the actions control")
                XCTAssertEqual(fill.maxX, parent.maxX, accuracy: 12)
                XCTAssertNil(frames.values["projectFill:" + groupID])
                if let unassignedThread {
                    let unassignedFill = try XCTUnwrap(frames.values["chatFill:" + unassignedThread.id.uuidString])
                    let unassignedTitle = try XCTUnwrap(frames.values["chatTitle:" + unassignedThread.id.uuidString])
                    XCTAssertEqual(unassignedFill.minX, parent.minX, accuracy: 2)
                    XCTAssertEqual(unassignedTitle.minX - unassignedFill.minX, Spectrum.Space.sm, accuracy: 2)
                }
            }
            let scroll = try XCTUnwrap(descendants(host).compactMap { $0 as? NSScrollView }.first { view in
                view.convert(view.bounds, to: host).midX < 300
            })
            if testOffscreenAX {
                let navigation = try XCTUnwrap(sidebarCleanupFindAX(windowTitle: window.title,
                    label: "Workspace navigation", role: kAXScrollAreaRole))
                var rawChildren: CFTypeRef?
                XCTAssertEqual(AXUIElementCopyAttributeValue(navigation, kAXChildrenAttribute as CFString,
                                                            &rawChildren), .success)
                let children = try XCTUnwrap(rawChildren as? [AXUIElement])
                let farChat = try XCTUnwrap(children.first { element in
                    var label: CFTypeRef?
                    return AXUIElementCopyAttributeValue(element, kAXDescriptionAttribute as CFString, &label) == .success &&
                        label as? String == "Chat: Synthetic 0-0"
                })
                let initialY = try sidebarCleanupAXPosition(farChat).y
                let viewportY = try sidebarCleanupAXPosition(navigation).y
                XCTAssertGreaterThan(initialY, viewportY + scroll.bounds.height)
                XCTAssertEqual(AXUIElementPerformAction(farChat, "AXScrollToVisible" as CFString), .success)
                await nextMainQueueTurn()
                host.layoutSubtreeIfNeeded()
                let revealedY = try sidebarCleanupAXPosition(farChat).y
                XCTAssertGreaterThanOrEqual(revealedY, viewportY - 1)
                XCTAssertLessThan(revealedY, viewportY + scroll.bounds.height)
                return
            }
            if forceReduceMotion {
                let button = try XCTUnwrap(sidebarCleanupFindAX(windowTitle: window.title,
                    label: "Hide Sidebar", role: kAXButtonRole))
                XCTAssertEqual(AXUIElementPerformAction(button, kAXPressAction as CFString), .success)
                await nextMainQueueTurn()
                host.layoutSubtreeIfNeeded()
                let show = try XCTUnwrap(sidebarCleanupFindAX(windowTitle: window.title,
                    label: "Show Sidebar", role: kAXButtonRole))
                XCTAssertNil(try sidebarCleanupFindAX(windowTitle: window.title, label: "Workspace navigation"))
                XCTAssertEqual(AXUIElementPerformAction(show, kAXPressAction as CFString), .success)
                await nextMainQueueTurn()
                host.layoutSubtreeIfNeeded()
                XCTAssertNotNil(try sidebarCleanupFindAX(windowTitle: window.title, label: "Workspace navigation"))
                return
            }
            let document = try XCTUnwrap(scroll.documentView)
            XCTAssertFalse(descendants(document).contains { $0 is NSTableView },
                           "The sidebar must not run a table row-height delegate during AX reads")
            // Exercise both ends, then prove the first item occupies the visible clip.
            let maximum = max(0, document.bounds.height - scroll.contentView.bounds.height)
            scroll.contentView.scroll(to: .init(x: 0, y: document.isFlipped ? maximum : 0))
            scroll.reflectScrolledClipView(scroll.contentView)
            scroll.contentView.scroll(to: .init(x: 0, y: document.isFlipped ? 0 : maximum))
            scroll.reflectScrolledClipView(scroll.contentView)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
            let firstID = try XCTUnwrap(NativeChatProjectGroup.groups(threads: workspace.recentChats, selected: workspace.selectedChatProject, order: library.sidebarOrder.order.projects).first?.id)
            let first = try XCTUnwrap(frames.values["project:" + firstID], "First project is unreachable")
            let list = try XCTUnwrap(frames.values["list"])
            let scrollInHost = scroll.convert(scroll.bounds, to: host)
            let clipInHost = scroll.contentView.convert(scroll.contentView.bounds, to: host)
            let clip = clipInHost.offsetBy(dx: list.minX - scrollInHost.minX, dy: list.minY - scrollInHost.minY)
            XCTAssertTrue(clip.insetBy(dx: -1, dy: -1).contains(first), "First project must be fully inside the visible sidebar scroll clip after scrolling to the beginning")

            if reloadDuringAX {
                let thread = try XCTUnwrap(workspace.recentChats.first)
                let initialLabel = "Chat: \(thread.title)"
                let renamedTitle = "Renamed during the sidebar AX walk"
                _ = window.accessibilityChildren()
                XCTAssertNotNil(try sidebarCleanupFindAX(windowTitle: window.title, label: initialLabel, role: kAXButtonRole))

                async let renamed = library.rename(threadID: thread.id, expectedRevision: thread.revision,
                                                   title: renamedTitle)
                let deadline = ContinuousClock.now + .seconds(3)
                var updatedRow: AXUIElement?
                repeat {
                    updatedRow = try sidebarCleanupFindAX(windowTitle: window.title,
                        label: "Chat: \(renamedTitle)", role: kAXButtonRole)
                    if updatedRow != nil { break }
                    try await Task.sleep(for: .milliseconds(25))
                } while ContinuousClock.now < deadline
                _ = try await renamed
                XCTAssertNotNil(updatedRow)
                XCTAssertNil(try sidebarCleanupFindAX(windowTitle: window.title, label: initialLabel, role: kAXButtonRole))
            }

        }
    }

    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

}

private final class SidebarReloadAXView: NSView {
    var readChildren: () -> [NSAccessibilityElement] = { [] }

    override func accessibilityChildren() -> [Any]? {
        readChildren()
    }
}

private actor Sidebar261Profile: NativeDeviceProfileProviding {
    let owner: LocalProfileID; var sequence: UInt64 = 0
    init(_ owner: LocalProfileID) { self.owner = owner }
    func bootstrap() -> LocalProfileID { owner }
    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        sequence += 1; return try .init(sequence: sequence)
    }
}
@MainActor private struct Sidebar261Preferences: NativeModelPreferences {
    func read() throws -> Data? { nil }
    func write(_ value: Data) throws {}
}
private struct Sidebar261Vault: NativeModelCredentialVault {
    func load(kind: NativeLocalProviderKind, endpoint: String) async throws -> String? { nil }
    func save(_ value: String?, kind: NativeLocalProviderKind, endpoint: String) async throws {}
}
private actor Sidebar261PresentationStorage: WorkspacePresentationStoring {
    let memory = WorkspacePresentationMemoryStorage()
    func load() async throws -> WorkspacePresentationDocument? { await memory.load() }
    func replace(_ document: WorkspacePresentationDocument, expecting prior: WorkspacePresentationDocument?) async throws -> Bool {
        await memory.replace(document, expecting: prior)
    }
}

@MainActor private final class Sidebar261Frames { var values: [String: CGRect] = [:] }
