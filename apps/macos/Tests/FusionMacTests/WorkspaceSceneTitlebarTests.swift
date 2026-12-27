import AppKit
import ApplicationServices
import FusionCore
import Observation
import SwiftUI
import XCTest
@testable import FusionMac

/// A real SwiftUI WindowGroup exercises the native toolbar that NSHostingView omits.
@MainActor final class WorkspaceSceneTitlebarTests: XCTestCase {
    func testActualSettingsWindowContentStaysBelowNativeTitlebar() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        guard #available(macOS 26, *) else { throw XCTSkip("NSHostingSceneRepresentation requires macOS 26") }

        let suite = "FusionSettingsTitlebar-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(NativeSettingsTab.general.rawValue, forKey: NativeSettingsTab.storageKey)
        let connection = NativeConnectionStore(client: SceneTitlebarDeniedAuthClient(),
            vault: SceneTitlebarAccountVault(), metadata: SceneTitlebarAccountMetadata(),
            browser: SceneTitlebarDeniedBrowser())
        let models = NativeModelConnectionStore(preferences: SceneTitlebarPreferences(), vault: SceneTitlebarVault(),
                                                catalog: SceneTitlebarDeniedCatalog(),
                                                contextProbe: SceneTitlebarDeniedContextProbe())
        let codex = NativeCodexSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured },
                                                 openBrowser: { _ in false })
        let claude = NativeClaudeSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured },
                                                   openBrowser: { _ in false })
        let appearance = SceneTitlebarAppearance()
        let fixtureID = "fusion-settings-titlebar"
        let scene = NSHostingSceneRepresentation {
            WindowGroup(FusionSettingsView.windowTitle, id: fixtureID) {
                FusionSettingsView()
                    .environment(NativeSettingsWorkspaceRouter())
                    .environment(connection).environment(models)
                    .environment(codex).environment(claude)
                    .defaultAppStorage(defaults)
                    .preferredColorScheme(appearance.scheme)
            }
            .defaultSize(width: FusionSettingsView.defaultWidth, height: FusionSettingsView.defaultHeight)
            .windowResizability(.contentMinSize)
        }
        let app = NSApplication.shared
        XCTAssertTrue(app.activationPolicy() == .regular || app.setActivationPolicy(.regular))
        let existing = Set(app.windows.map(\.windowNumber))
        app.addSceneRepresentation(scene)
        app.finishLaunching()
        app.activate(ignoringOtherApps: true)
        scene.environment.openWindow(id: fixtureID)
        var found: NSWindow?
        for _ in 0..<100 {
            found = app.windows.first { !existing.contains($0.windowNumber) && $0.isVisible }
            if found != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let window = try XCTUnwrap(found)
        window.makeKeyAndOrderFront(nil)
        let axWindow = try await waitForAXWindow(window)
        XCTAssertTrue(window.styleMask.contains(.resizable))
        XCTAssertTrue(window.standardWindowButton(.zoomButton)?.isEnabled == true)
        defer {
            if window.styleMask.contains(.fullScreen) { window.toggleFullScreen(nil) }
            window.orderOut(nil)
            window.close()
        }
        for fullScreen in [false, true] {
            if fullScreen {
                window.collectionBehavior.insert(.fullScreenPrimary)
                let entered = XCTNSNotificationExpectation(name: NSWindow.didEnterFullScreenNotification, object: window)
                window.toggleFullScreen(nil)
                await fulfillment(of: [entered], timeout: 12)
            }
            for scheme: ColorScheme in [.dark, .light] {
                appearance.scheme = scheme
                for tab: NativeSettingsTab in [.general, .account] {
                    defaults.set(tab.rawValue, forKey: NativeSettingsTab.storageKey)
                    try await Task.sleep(for: .milliseconds(250))
                    try assertApplicationAXBelowTitlebar(window: window,
                        context: "Settings \(tab.rawValue) \(scheme) full screen \(fullScreen)",
                        axWindow: axWindow, requiredName: tab == .general ? "Appearance" : "Sign in using browser")
                    try assertOnlyNativeChromeAboveContent(window: window,
                        context: "Settings \(tab.rawValue) \(scheme) full screen \(fullScreen)")
                    var actual: NSColor?, rail: NSColor?
                    window.effectiveAppearance.performAsCurrentDrawingAppearance {
                        actual = window.backgroundColor.usingColorSpace(.deviceRGB)
                        rail = Spectrum.nativeRail.usingColorSpace(.deviceRGB)
                    }
                    let native = try XCTUnwrap(actual), expected = try XCTUnwrap(rail)
                    XCTAssertEqual(native.redComponent, expected.redComponent, accuracy: 0.01)
                    XCTAssertEqual(native.greenComponent, expected.greenComponent, accuracy: 0.01)
                    XCTAssertEqual(native.blueComponent, expected.blueComponent, accuracy: 0.01)
                }
            }
        }
        if window.styleMask.contains(.fullScreen) {
            let exited = XCTNSNotificationExpectation(name: NSWindow.didExitFullScreenNotification, object: window)
            window.toggleFullScreen(nil)
            await fulfillment(of: [exited], timeout: 12)
            XCTAssertFalse(window.styleMask.contains(.fullScreen))
        }
    }

    func testSceneUsesNativeRailBackgroundAndKeepsContentBelowTitlebar() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        guard #available(macOS 26, *) else { throw XCTSkip("NSHostingSceneRepresentation requires macOS 26") }

        try requireHostedDisplay("before scene launch")
        let owner = LocalProfileID()
        let suite = "FusionSceneTitlebar-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let projectStorage = SceneTitlebarProjectStorage()
        let profile = SceneTitlebarProfile(owner: owner)
        let library = NativeChatLibraryService(ownerID: owner, profile: profile,
                                               storage: NativeChatThreadMemoryStorage())
        await library.load()
        let chat = try await library.createThread()
        let chatTitle = "Can you search for a one terabyte drive and compare the options?"
        _ = try await library.rename(threadID: chat.id, expectedRevision: chat.revision, title: chatTitle)
        let workspace = WorkspaceStore(agentApprovalSettings: NativeAgentApprovalSettings(defaults: defaults))
        workspace.bindChatLibrary(library)
        workspace.selectChat(threadID: chat.id)
        let bookmarks = NativeMemoryGalaxyBookmarks(defaults: defaults)
        let device = NativeDeviceServices(rootURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("FusionSceneTitlebar-\(UUID())"),
            projectStorage: projectStorage, profileStore: profile,
            chatStorage: NativeChatThreadMemoryStorage(),
            presentationStorage: WorkspacePresentationMemoryStorage())
        await device.start()
        XCTAssertEqual(device.profileID, owner)
        let projects = try XCTUnwrap(device.projects)
        workspace.projects = projects.makeWindow()
        let models = NativeModelConnectionStore(preferences: SceneTitlebarPreferences(),
                                                vault: SceneTitlebarVault(), catalog: SceneTitlebarDeniedCatalog(),
                                                contextProbe: SceneTitlebarDeniedContextProbe())
        let selection = NativeChatModelSelectionStore(defaults: defaults)
        let codex = NativeCodexSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured },
                                                 openBrowser: { _ in false })
        let claude = NativeClaudeSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured },
                                                   openBrowser: { _ in false })
        let connection = NativeConnectionStore(client: SceneTitlebarDeniedAuthClient(),
            vault: SceneTitlebarAccountVault(), metadata: SceneTitlebarAccountMetadata(),
            browser: SceneTitlebarDeniedBrowser())
        let quit = NativeQuitCoordinator(present: { _, decide in decide(.cancel) })
        let appearance = SceneTitlebarAppearance()

        let scene = NSHostingSceneRepresentation {
            WindowGroup("Fusion Scene Titlebar Fixture", id: "fusion-scene-titlebar") {
                WorkspaceRootView(workspace: workspace, memoryVaults: bookmarks)
                    .environment(projects).environment(library).environment(models)
                    .environment(selection).environment(codex).environment(claude)
                    .environment(connection).environment(device).environment(quit)
                    .defaultAppStorage(defaults)
                    .preferredColorScheme(appearance.scheme)
                    .tint(Spectrum.accent)
            }
            .defaultSize(width: 1280, height: 820)
            .windowToolbarStyle(.unifiedCompact(showsTitle: false))
        }
        let app = NSApplication.shared
        XCTAssertTrue(app.activationPolicy() == .regular || app.setActivationPolicy(.regular))
        let existing = Set(app.windows.map(\.windowNumber))
        app.addSceneRepresentation(scene)
        app.finishLaunching()
        app.activate(ignoringOtherApps: true)
        scene.environment.openWindow(id: "fusion-scene-titlebar")
        let window = try await waitForSceneWindow(excluding: existing, accessibilityTitle: chatTitle)
        window.makeKeyAndOrderFront(nil)
        let axWindow = try await waitForAXWindow(window)
        raiseTitlebarFixture(window, axWindow: axWindow)
        addTeardownBlock { @MainActor in
            if let drain = workspace.finishNativeClose() { _ = await drain.value }
            _ = await workspace.finishClosedWindowCleanup()
        }
        defer {
            if window.styleMask.contains(.fullScreen) { window.toggleFullScreen(nil) }
            window.orderOut(nil)
            window.close()
        }

        XCTAssertNotNil(window.titlebarAccessoryViewControllers.first { $0 is WorkspaceSidebarAccessory },
                        "The scene fixture must install its sidebar titlebar accessory")

        if let path = ProcessInfo.processInfo.environment["FUSION_74C_CONTEXT_CAPTURES"] {
            let destination = try XCTUnwrap(DisposableTestRoot.isCapturePath(path, prefix: "fusion-74c-context-")
                ? URL(fileURLWithPath: path, isDirectory: true) : nil)
            workspace.select(.chat)
            workspace.setFocusFieldActive(true)
            for (scheme, label) in [(ColorScheme.dark, "dark"), (.light, "light")] {
                appearance.scheme = scheme
                try await Task.sleep(for: .milliseconds(500))
                XCTAssertTrue(workspace.isFocusFieldActive)
                XCTAssertNotNil(try findSidebarToggle(label: "Show Sidebar", windowTitle: window.title))
                let content = try XCTUnwrap(window.contentView)
                let size = content.bounds.size
                let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil,
                    pixelsWide: max(1, Int(size.width * 0.1)), pixelsHigh: max(1, Int(size.height * 0.1)),
                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                bitmap.size = size
                content.cacheDisplay(in: content.bounds, to: bitmap)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    .write(to: destination.appendingPathComponent("focus-field-workspace-\(label)-0.1.png"),
                           options: .withoutOverwriting)
            }
            workspace.setFocusFieldActive(false)
        }

        try await assertDestinationContentBelowTitlebar(window: window, axWindow: axWindow, workspace: workspace,
                                                         phase: "windowed")
        try await assertShowIsKeptWhenAHideEnds(window: window, axWindow: axWindow)

        raiseTitlebarFixture(window, axWindow: axWindow)
        window.collectionBehavior.insert(.fullScreenPrimary)
        let entered = XCTNSNotificationExpectation(name: NSWindow.didEnterFullScreenNotification,
                                                   object: window)
        window.toggleFullScreen(nil)
        await fulfillment(of: [entered], timeout: 12)
        let spaceDeadline = ContinuousClock.now + .seconds(5)
        // AppKit can finish the transition before switching to the fixture's Space.
        while !window.isOnActiveSpace, ContinuousClock.now < spaceDeadline {
            raiseTitlebarFixture(window, axWindow: axWindow)
            try await Task.sleep(for: .milliseconds(100))
        }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(window.styleMask.contains(.fullScreen))
        try await assertDestinationContentBelowTitlebar(window: window, axWindow: axWindow, workspace: workspace,
                                                         phase: "full screen")
        for (label, scheme) in [("dark", ColorScheme.dark), ("light", ColorScheme.light)] {
            appearance.scheme = scheme
            try await Task.sleep(for: .milliseconds(500))
            try writeFullScreenChromeTreeIfRequested(window: window, theme: label)
            try await pauseForComposedCaptureIfRequested(window: window, theme: label)
            try assertOwnedChromeRail(window: window, accessory: try XCTUnwrap(
                window.titlebarAccessoryViewControllers.first { $0 is WorkspaceSidebarAccessory } as? WorkspaceSidebarAccessory),
                scheme: scheme, label: label)
        }
        workspace.requestPreset(.chatCode)
        try await Task.sleep(for: .milliseconds(500))
        try assertOwnedChromeRail(window: window, accessory: try XCTUnwrap(
            window.titlebarAccessoryViewControllers.first { $0 is WorkspaceSidebarAccessory } as? WorkspaceSidebarAccessory),
            scheme: .light, label: "light with Code panel")
        workspace.requestPreset(.chat)
        try await Task.sleep(for: .milliseconds(500))
        let exited = XCTNSNotificationExpectation(name: NSWindow.didExitFullScreenNotification,
                                                  object: window)
        window.toggleFullScreen(nil)
        await fulfillment(of: [exited], timeout: 12)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(window.styleMask.contains(.fullScreen))
        XCTAssertTrue(window.standardWindowButton(.closeButton)?.window === window)
        XCTAssertTrue(window.titlebarAccessoryViewControllers.first { $0 is WorkspaceSidebarAccessory }?.view.window === window)
        XCTAssertFalse(descendants(try XCTUnwrap(window.contentView?.superview)).contains {
            $0.identifier?.rawValue == "Fusion.FullScreenToolbarRailFill"
        }, "The auxiliary rail fill must leave the ordinary window after exit")
    }

    private func raiseTitlebarFixture(_ window: NSWindow, axWindow: AXUIElement) {
        let application = AXUIElementCreateApplication(getpid())
        _ = AXUIElementSetAttributeValue(application, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        _ = AXUIElementPerformAction(axWindow, kAXRaiseAction as CFString)
        window.makeKeyAndOrderFront(nil)
    }

    /// "Show" can arrive in the same turn in which a hide ends. The end of the hide must not replace it.
    private func assertShowIsKeptWhenAHideEnds(window: NSWindow, axWindow: AXUIElement) async throws {
        let accessory = try XCTUnwrap(window.titlebarAccessoryViewControllers.first {
            $0 is WorkspaceSidebarAccessory
        } as? WorkspaceSidebarAccessory)
        for round in 1...5 {
            accessory.setSidebarVisible(true)
            try await Task.sleep(for: .milliseconds(500))
            accessory.setSidebarVisible(false)
            try await Task.sleep(for: .milliseconds(60))
            // Holds the main thread until the hide is due, so both run in one turn.
            usleep(250_000)
            accessory.setSidebarVisible(true)
            try await Task.sleep(for: .milliseconds(700))
            raiseTitlebarFixture(window, axWindow: axWindow)
            XCTAssertNotNil(try findSidebarToggle(label: "Hide Sidebar", windowTitle: window.title), "Round \(round)")
        }
    }

    private func assertDestinationContentBelowTitlebar(window: NSWindow, axWindow: AXUIElement, workspace: WorkspaceStore,
                                                       phase: String) async throws {
        try requireHostedDisplay(phase, window: window)
        let accessory = try XCTUnwrap(window.titlebarAccessoryViewControllers.first {
            $0 is WorkspaceSidebarAccessory
        } as? WorkspaceSidebarAccessory)
        for destination: NavigationDestination in [.chat, .code, .browser, .memory] {
            workspace.select(destination)
            try await Task.sleep(for: .milliseconds(150))
            for sidebarVisible in [true, false] {
                accessory.setSidebarVisible(sidebarVisible)
                try await Task.sleep(for: .milliseconds(150))
                let label = sidebarVisible ? "Hide Sidebar" : "Show Sidebar"
                var toggle = try findSidebarToggle(label: label, windowTitle: window.title)
                if phase == "windowed" {
                    let axDeadline = ContinuousClock.now + .seconds(2)
                    while toggle == nil, ContinuousClock.now < axDeadline {
                        raiseTitlebarFixture(window, axWindow: axWindow)
                        try await Task.sleep(for: .milliseconds(50))
                        toggle = try findSidebarToggle(label: label, windowTitle: window.title)
                    }
                    XCTAssertNotNil(toggle, "Native sidebar button must remain reachable")
                }
                try assertApplicationAXBelowTitlebar(window: window,
                    context: "\(phase) \(destination.rawValue) sidebar \(sidebarVisible)",
                    axWindow: axWindow, sidebarVisible: sidebarVisible, destination: destination, toggle: toggle)
            }
        }
        try assertOnlyNativeChromeAboveContent(window: window, context: phase)
    }

    private func assertOnlyNativeChromeAboveContent(window: NSWindow, context: String) throws {
        let frame = try XCTUnwrap(window.contentView?.superview)
        let content = try XCTUnwrap(window.contentView)
        let index = try XCTUnwrap(frame.subviews.firstIndex(of: content))
        let higherSiblings = frame.subviews.dropFirst(index + 1)
        let nativeControls = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton]
            .compactMap { window.standardWindowButton($0) }
        let chromeAccessory = window.titlebarAccessoryViewControllers.first { $0 is WorkspaceSidebarAccessory }?.view
        XCTAssertTrue(higherSiblings.allSatisfy { sibling in
            nativeControls.contains { $0.isDescendant(of: sibling) }
                || chromeAccessory?.isDescendant(of: sibling) == true
        }, "\(context): only native controls may occupy a sibling above the content view")
    }

    private func findSidebarToggle(label: String, windowTitle: String) throws -> AXUIElement? {
        try sidebarCleanupFindAX(windowTitle: windowTitle, label: label, role: kAXButtonRole)
    }

    private func requireHostedDisplay(_ context: String, window: NSWindow? = nil) throws {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        let locked = session?["CGSSessionScreenIsLocked"] as? Bool == true
        let display = CGMainDisplayID()
        let asleep = CGDisplayIsAsleep(display) != 0
        let screens = NSScreen.screens.map { "\($0.frame), scale \($0.backingScaleFactor)" }
        print("TITLEBAR_DISPLAY \(context): screen locked=\(locked) asleep=\(asleep) screens=\(screens); visible=\(window?.isVisible ?? false) key=\(window?.isKeyWindow ?? false) activeSpace=\(window?.isOnActiveSpace ?? false) frame=\(String(describing: window?.frame))")
        guard !screens.isEmpty, !locked, !asleep,
              window.map({ $0.isVisible && $0.isOnActiveSpace && !$0.isMiniaturized }) ?? true else {
            XCTFail("Titlebar geometry needs an unlocked, awake display and a visible fixture window on the active Space.")
            throw SceneTitlebarFailure.inactiveDisplay
        }
    }

    private func assertApplicationAXBelowTitlebar(window: NSWindow, context: String, axWindow: AXUIElement,
                                                 sidebarVisible: Bool? = nil, destination: NavigationDestination? = nil,
                                                 toggle: AXUIElement? = nil, requiredName: String? = nil) throws {
        let windowTop = try sidebarCleanupAXPosition(axWindow).y
        let screenTop = try XCTUnwrap(NSScreen.screens.first).frame.maxY
        let layoutBoundary = screenTop - window.convertToScreen(window.contentLayoutRect).maxY
        let chrome = window.standardWindowButton(.closeButton)?.window
        let visibleAuxiliary: NSWindow? = if window.styleMask.contains(.fullScreen),
            let chrome, chrome !== window, chrome.isVisible { chrome } else { nil }
        let visibleChromeBoundary = visibleAuxiliary.map { screenTop - $0.frame.minY } ?? layoutBoundary
        let boundary = max(layoutBoundary, visibleChromeBoundary)
        let nativeFrame = visibleAuxiliary.map { window.frame.union($0.frame) } ?? window.frame
        let visibleAXBounds = CGRect(x: nativeFrame.minX, y: screenTop - nativeFrame.maxY,
                                     width: nativeFrame.width, height: nativeFrame.height)
        if window.styleMask.contains(.fullScreen) {
            XCTAssertGreaterThanOrEqual(boundary, windowTop - 1,
                "\(context): full-screen chrome boundary must remain inside its window")
        } else {
            XCTAssertGreaterThan(boundary, windowTop + 8,
                "\(context): titlebar boundary must be measurable")
        }
        func read(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
            var value: CFTypeRef?
            return AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success ? value : nil
        }
        let nativeChrome = [kAXCloseButtonAttribute, kAXMinimizeButtonAttribute,
                            kAXZoomButtonAttribute, kAXFullScreenButtonAttribute,
                            kAXTitleUIElementAttribute]
            .compactMap { attribute -> AXUIElement? in
                guard let value = read(axWindow, attribute), CFGetTypeID(value) == AXUIElementGetTypeID() else {
                    return nil
                }
                return (value as! AXUIElement)
            } + [toggle].compactMap { $0 }
        var queue = [(axWindow, false)]
        var cursor = 0
        var checked = 0
        var names = Set<String>()
        var workspaceMenuTitle: String?
        while cursor < queue.count && cursor < 1024 {
            let (element, withinToolbar) = queue[cursor]
            cursor += 1
            if nativeChrome.contains(where: { CFEqual($0, element) }) { continue }
            let role = read(element, kAXRoleAttribute) as? String
            let label = (read(element, kAXTitleAttribute) as? String)
                ?? (read(element, kAXDescriptionAttribute) as? String)
                ?? (read(element, kAXValueAttribute) as? String) ?? ""
            // Full screen AppKit can vend a second AX proxy for the same owned
            // titlebar accessory; the identity is attached only by AppKit host.
            if sidebarVisible != nil, role == kAXButtonRole,
               read(element, kAXIdentifierAttribute) as? String == WorkspaceSidebarAccessory.toggleAccessibilityIdentifier {
                XCTAssertEqual(label, sidebarVisible == true ? "Hide Sidebar" : "Show Sidebar")
                continue
            }
            let workspaceToolbar = sidebarVisible != nil && (withinToolbar || role == kAXToolbarRole)
            if workspaceToolbar, read(element, kAXIdentifierAttribute) as? String == "workspace.titlebar.context" {
                workspaceMenuTitle = read(element, kAXValueAttribute) as? String
            }
            if ([kAXStaticTextRole, kAXHeadingRole, kAXButtonRole, kAXRadioButtonRole,
                kAXCheckBoxRole, kAXPopUpButtonRole, kAXMenuButtonRole,
                kAXTextFieldRole, kAXTextAreaRole].contains(role ?? "")
                || (sidebarVisible != nil && role == kAXImageRole)),
               let position = read(element, kAXPositionAttribute), let size = read(element, kAXSizeAttribute),
               CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() {
                var origin = CGPoint.zero, dimensions = CGSize.zero
                if AXValueGetValue(position as! AXValue, .cgPoint, &origin),
                   AXValueGetValue(size as! AXValue, .cgSize, &dimensions),
                   dimensions.width > 0, dimensions.height > 0,
                   visibleAXBounds.intersects(CGRect(origin: origin, size: dimensions)) {
                    if workspaceToolbar {
                        XCTAssertLessThanOrEqual(origin.y + dimensions.height, boundary + 1,
                            "\(context): toolbar control \(label) extends into workspace content")
                    } else {
                        checked += 1
                        if !label.isEmpty { names.insert(label) }
                        XCTAssertGreaterThanOrEqual(origin.y, boundary - 1,
                            "\(context): \(role ?? "") \(label) at \(origin.y) overlaps titlebar ending at \(boundary)")
                    }
                }
            }
            if let children = read(element, kAXChildrenAttribute) as? [AXUIElement] {
                queue.append(contentsOf: children.map { ($0, workspaceToolbar) })
            }
        }
        XCTAssertLessThan(cursor, 1024, "\(context): accessibility scan was truncated")
        XCTAssertGreaterThan(checked, 4, "\(context): fixture did not expose enough application controls. Checked labels: \(names.sorted())")
        if sidebarVisible == true {
            XCTAssertTrue(names.contains("Home"), "\(context): Home must be in the checked content tree")
            XCTAssertTrue(names.contains("Fusion"), "\(context): sidebar header must be in the checked content tree")
        } else if sidebarVisible == false {
            XCTAssertFalse(names.contains("Home"), "\(context): hidden sidebar must leave the content tree")
        }
        if destination == .chat {
            XCTAssertEqual(workspaceMenuTitle, "Can you search for a one terabyte drive and compare the options?",
                "\(context): the docked chat title must remain accessible in the toolbar")
        }
        if destination == .memory {
            XCTAssertTrue(names.contains("Memory Vault"), "\(context): Memory Vault title must be checked")
            XCTAssertTrue(names.contains("Your Markdown notes"), "\(context): Vault mode hint must be checked")
        }
        if let requiredName {
            XCTAssertTrue(names.contains(requiredName), "\(context): \(requiredName) must be checked")
        }
    }

    private func waitForSceneWindow(excluding existing: Set<Int>, accessibilityTitle: String) async throws -> NSWindow {
        for _ in 0..<100 {
            if let window = NSApp.windows.first(where: {
                !existing.contains($0.windowNumber) && $0.isVisible && $0.title == accessibilityTitle
            }) { return window }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw SceneTitlebarFailure.missingWindow
    }

    private func waitForAXWindow(_ window: NSWindow) async throws -> AXUIElement {
        var lastError: Error?
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            let title = window.title
            if !title.isEmpty {
                do {
                    if let axWindow = try sidebarCleanupFindAX(windowTitle: title,
                                                                label: title, role: kAXWindowRole) {
                        return axWindow
                    }
                } catch { lastError = error }
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw lastError ?? SceneTitlebarFailure.missingAXWindow
    }

    private func assertOwnedChromeRail(window: NSWindow, accessory: WorkspaceSidebarAccessory,
                                       scheme: ColorScheme, label: String) throws {
        let chrome = try XCTUnwrap(window.standardWindowButton(.closeButton)?.window)
        XCTAssertFalse(chrome === window)
        XCTAssertTrue(accessory.view.window === chrome)
        XCTAssertFalse(descendants(try XCTUnwrap(chrome.contentView)).contains {
            $0.identifier?.rawValue == "Fusion.FullScreenToolbarRailFill"
        }, "\(label): no painted view may be installed in the auxiliary toolbar window")
        let expectedName: NSAppearance.Name = scheme == .dark ? .darkAqua : .aqua
        XCTAssertEqual(chrome.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), expectedName,
                       "The auxiliary toolbar must follow the Scene's \(label) appearance")
        XCTAssertEqual(chrome.frame.width, window.frame.width, accuracy: 1,
                       "The native auxiliary toolbar must span the workspace")
        // NSToolbarFullScreenWindow ignores backgroundColor assignments and reports clear.
        // Its rendered strip color is checked in the composed app capture.
    }

    private func pauseForComposedCaptureIfRequested(window: NSWindow, theme: String) async throws {
        guard let path = ProcessInfo.processInfo.environment["FUSION_TITLEBAR_COMPOSED_PAUSE"] else { return }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let ready = directory.appendingPathComponent("\(theme).ready.json")
        let continuation = directory.appendingPathComponent("\(theme).continue")
        let chrome = try XCTUnwrap(window.standardWindowButton(.closeButton)?.window)
        let metadata = ["stage": "full screen", "theme": theme,
                        "windowClass": String(reflecting: type(of: chrome)), "title": "Fusion scene fixture"]
        try JSONSerialization.data(withJSONObject: metadata).write(to: ready, options: .atomic)
        for _ in 0..<450 {
            if FileManager.default.fileExists(atPath: continuation.path) { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTFail("Composed capture for \(theme) was not continued within 45 seconds")
    }

    private func writeFullScreenChromeTreeIfRequested(window: NSWindow, theme: String) throws {
        guard let path = ProcessInfo.processInfo.environment["FUSION_FULLSCREEN_CHROME_TREE"] else { return }
        let chrome = try XCTUnwrap(window.standardWindowButton(.closeButton)?.window)
        let root = try XCTUnwrap(chrome.contentView)
        var rows: [[String: Any]] = []
        func components(_ color: NSColor?) -> [Int]? {
            guard let color = color?.usingColorSpace(.sRGB) else { return nil }
            return [color.redComponent, color.greenComponent, color.blueComponent, color.alphaComponent]
                .map { Int(($0 * 255).rounded()) }
        }
        func visit(_ view: NSView, depth: Int) {
            guard rows.count < 256 else { return }
            var row: [String: Any] = [
                "class": String(reflecting: type(of: view)), "depth": depth,
                "frame": [view.frame.minX, view.frame.minY, view.frame.width, view.frame.height],
                "opaque": view.isOpaque, "wantsLayer": view.wantsLayer
            ]
            if let effect = view as? NSVisualEffectView {
                row["material"] = effect.material.rawValue
                row["blendingMode"] = effect.blendingMode.rawValue
            }
            if let layerColor = view.layer?.backgroundColor,
               let color = components(NSColor(cgColor: layerColor)) { row["layerBackgroundSRGBA"] = color }
            rows.append(row)
            for child in view.subviews { visit(child, depth: depth + 1) }
        }
        visit(root, depth: 0)
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let result: [String: Any] = [
            "theme": theme, "windowClass": String(reflecting: type(of: chrome)),
            "windowBackgroundSRGBA": components(chrome.backgroundColor) ?? [],
            "windowFrame": [chrome.frame.minX, chrome.frame.minY, chrome.frame.width, chrome.frame.height],
            "views": rows
        ]
        try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
            .write(to: directory.appendingPathComponent("\(theme).json"), options: .atomic)
    }

    private func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }

}

@MainActor @Observable private final class SceneTitlebarAppearance {
    var scheme: ColorScheme = .dark
}

private enum SceneTitlebarFailure: Error { case missingWindow, missingAXWindow, networkDenied, inactiveDisplay }

private struct SceneTitlebarDeniedCatalog: NativeModelCatalog {
    func models(kind: NativeLocalProviderKind, baseURL: String, apiKey: String?) async throws -> [String] {
        throw SceneTitlebarFailure.networkDenied
    }
}

private struct SceneTitlebarDeniedContextProbe: NativeModelContextProbing {
    func prove(_ snapshot: NativeModelRunConfigurationSnapshot) async throws -> NativeModelContextLiveProof {
        throw SceneTitlebarFailure.networkDenied
    }
}

private actor SceneTitlebarProjectStorage: ProjectGrantStoring {
    func load() -> ProjectGrantDocument? { nil }
    func replace(_: ProjectGrantRecord, expecting _: ProjectGrantRecord?) -> Bool { false }
    func remove(_: ProjectGrantRecord) -> Bool { false }
}

private actor SceneTitlebarProfile: NativeDeviceProfileProviding {
    let owner: LocalProfileID
    private var sequence: UInt64 = 0
    init(owner: LocalProfileID) { self.owner = owner }
    func bootstrap() -> LocalProfileID { owner }
    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        sequence += 1
        return try NativeChatMutationID(sequence: sequence)
    }
}

@MainActor private struct SceneTitlebarPreferences: NativeModelPreferences {
    func read() throws -> Data? { nil }
    func write(_: Data) throws {}
}

private struct SceneTitlebarVault: NativeModelCredentialVault {
    func load(kind: NativeLocalProviderKind, endpoint: String) async throws -> String? { nil }
    func save(_: String?, kind: NativeLocalProviderKind, endpoint: String) async throws {}
}

private actor SceneTitlebarDeniedAuthClient: NativeAuthClient {
    func start(_: NativeAuthAttempt) throws -> NativeAuthStart { throw NativeIdentityError.transportUnavailable }
    func exchange(start _: NativeAuthStart, code _: String, attempt _: NativeAuthAttempt) throws -> NativeSessionGrant {
        throw NativeIdentityError.transportUnavailable
    }
    func session(issuer _: NativeIssuer, accessToken _: NativeAccessToken) throws -> NativeSession {
        throw NativeIdentityError.transportUnavailable
    }
    func cancel(start _: NativeAuthStart, attempt _: NativeAuthAttempt) throws { throw NativeIdentityError.transportUnavailable }
    func revoke(issuer _: NativeIssuer, accessToken _: NativeAccessToken) throws { throw NativeIdentityError.transportUnavailable }
    func capabilities(issuer _: NativeIssuer) throws -> NativeCapabilityDescriptor { throw NativeIdentityError.transportUnavailable }
}

private actor SceneTitlebarAccountVault: NativeCredentialVault {
    func save(_: NativeAccessToken, for _: NativeCredentialKey) throws { throw NativeIdentityError.keychainUnavailable }
    func load(for _: NativeCredentialKey) -> NativeAccessToken? { nil }
    func remove(for _: NativeCredentialKey) throws { throw NativeIdentityError.keychainUnavailable }
}

private actor SceneTitlebarAccountMetadata: NativeAccountMetadataStorage {
    func load() -> [NativeStoredAccount] { [] }
    func upsert(_: NativeStoredAccount) throws { throw NativeIdentityError.metadataUnavailable }
    func replace(_: NativeStoredAccount, expecting _: NativeStoredAccount?) throws -> Bool {
        throw NativeIdentityError.metadataUnavailable
    }
    func remove(key _: NativeAccountKey, matchingSessionId _: UUID) throws { throw NativeIdentityError.metadataUnavailable }
    func restore(_: NativeStoredAccount?, replacing _: NativeStoredAccount) throws { throw NativeIdentityError.metadataUnavailable }
}

@MainActor private final class SceneTitlebarDeniedBrowser: NativeBrowserAuthenticating {
    func authenticate(at _: URL, callbackScheme _: String) async throws -> URL { throw NativeIdentityError.invalidCallback }
    func cancel() {}
}
