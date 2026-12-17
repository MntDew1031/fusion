import AppKit
import ApplicationServices
import Darwin
import FusionCore
import Observation
import SwiftUI
import XCTest
@testable import FusionMac

/// Hosted design evidence: real sidebar, retained chat/code panes and native work tabs.
/// No Fusion app bootstrap, project grant, account session, network or useful library.
@MainActor final class WorkspaceDesignVisualTests: XCTestCase {
    func testTitlebarUsesStaticContextAndMovesChatActionsIntoMoreMenu() throws {
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/FusionMac/Views/WorkspaceRootView.swift"), encoding: .utf8)
        let toolbarStart = try XCTUnwrap(source.range(of: "private var workspaceToolbar: some ToolbarContent"))
        let toolbar = try XCTUnwrap(String(source[toolbarStart.lowerBound...])
            .components(separatedBy: "private var canUseToolbarTools").first)
        let navigation = try XCTUnwrap(toolbar.components(separatedBy: "ToolbarItem(placement: .navigation)").last?
            .components(separatedBy: "ToolbarItemGroup(placement: .primaryAction)").first)
        let title = try XCTUnwrap(source.components(separatedBy: "private var workspaceNavigationTitle: some View").last?
            .components(separatedBy: "@ToolbarContentBuilder").first)
        let primaryActions = try XCTUnwrap(toolbar.components(separatedBy: "ToolbarItemGroup(placement: .primaryAction)").last)
        let chatActions = try String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/FusionMac/Views/WorkspaceChatControls.swift"), encoding: .utf8)

        XCTAssertTrue(title.contains("let title = workspaceContextTitle") && title.contains("Text(title)"),
                      "The titlebar context must be static text")
        XCTAssertFalse(navigation.contains("WorkspaceChatActions("), "The context title must not open a menu")
        XCTAssertFalse(primaryActions.contains("WorkspaceChatModelPicker("), "The model picker belongs in the composer")
        XCTAssertTrue(primaryActions.contains("WorkspaceChatActions("), "Keep the more menu mounted for its history sheet")
        XCTAssertTrue(primaryActions.contains("chatFirst: true"), "The more menu needs Chat above work actions")
        XCTAssertTrue(chatActions.contains("Section(\"Chat\")"))
        XCTAssertTrue(chatActions.contains("New Work Tab"), "Keep New Work Tab in the more menu")
        XCTAssertFalse(primaryActions.contains("Open Project…"))
        XCTAssertFalse(primaryActions.contains("New Chat"))
    }

    func testTitlebarShowsBareFolderAndChatTitleWithoutSharedCapsule() throws {
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/FusionMac/Views/WorkspaceRootView.swift"), encoding: .utf8)
        let toolbar = try XCTUnwrap(source.components(separatedBy: "private var workspaceToolbar: some ToolbarContent").last?
            .components(separatedBy: "private var canUseToolbarTools").first)
        let title = try XCTUnwrap(source.components(separatedBy: "private var workspaceNavigationTitle: some View").last?
            .components(separatedBy: "@ToolbarContentBuilder").first)
        let icon = try XCTUnwrap(title.range(of: "Image(systemName: \"folder\")"))
        XCTAssertTrue(title.contains("let title = workspaceContextTitle"))
        let chat = try XCTUnwrap(title.range(of: "Text(title)"))

        XCTAssertTrue(source.contains("workspace.projects?.selection?.displayName ?? \"No project\""))
        XCTAssertTrue(source.contains("workspace.associatedProject(for: paneID)?.displayName ?? \"No project\""))
        XCTAssertFalse(title.contains("Text(workspaceFolderName)"))
        XCTAssertLessThan(icon.lowerBound, chat.lowerBound)
        XCTAssertTrue(title.contains(".help(workspaceFolderName)"))
        XCTAssertTrue(title.contains("HStack(spacing: 8)"))
        XCTAssertTrue(title.contains(".font(.system(size: 14))"))
        XCTAssertTrue(title.contains(".foregroundStyle(.secondary)"))
        XCTAssertTrue(title.contains(".font(.system(size: 13))"))
        XCTAssertTrue(title.contains(".foregroundStyle(.primary)"))
        XCTAssertTrue(title.contains(".lineLimit(1)"))
        XCTAssertTrue(title.contains(".truncationMode(.tail)"))
        XCTAssertTrue(title.contains(".frame(maxWidth: 320, alignment: .leading)"))
        XCTAssertTrue(toolbar.contains("if #available(macOS 26.0, *)"))
        XCTAssertTrue(toolbar.contains(".sharedBackgroundVisibility(.hidden)"))
        XCTAssertTrue(source.contains(".accessibilityIdentifier(\"workspace.titlebar.context\")"))
        XCTAssertTrue(source.contains(".accessibilityValue(Text(verbatim: title))"))
        XCTAssertFalse(title.contains("Button("))
        XCTAssertFalse(title.contains("Menu("))
        XCTAssertFalse(title.contains("chevron"))
    }

    func testSelectChatsHeaderButtonStartsSelectionThroughAccessibility() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        defer { fflush(stdout) }
        let (window, _, workspace, _) = try await hostedSidebar()
        defer { window.orderOut(nil); window.close() }
        XCTAssertTrue(workspace.canSelectChats)
        let deadline = ContinuousClock.now + .seconds(5)
        var publishedButton: AXUIElement?
        repeat {
            publishedButton = try sidebarCleanupFindAX(windowTitle: window.title,
                label: "Select chats", role: kAXButtonRole)
            if publishedButton == nil { try await Task.sleep(for: .milliseconds(20)) }
        } while publishedButton == nil && ContinuousClock.now < deadline
        let button = try XCTUnwrap(publishedButton, "Hosted sidebar must publish the Select chats button")
        XCTAssertFalse(workspace.isSelectingChats)
        XCTAssertEqual(AXUIElementPerformAction(button, kAXPressAction as CFString), .success)
        XCTAssertTrue(workspace.isSelectingChats)
    }

    func testFirstRailButtonIsCentredOnSidebarHeaderRow() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let (window, _, _, frames) = try await hostedSidebar()
        defer { window.orderOut(nil); window.close() }
        for name in ["Home", "New chat"] {
            XCTAssertNotNil(try sidebarCleanupFindAX(windowTitle: window.title, label: name, role: kAXButtonRole))
        }
        let card = try XCTUnwrap(frames.values["card"])
        let railButton = try XCTUnwrap(frames.values["railFirst"])
        let headerButton = try XCTUnwrap(frames.values["headerFirst"])
        XCTAssertEqual(railButton.size, CGSize(width: 36, height: 36))
        XCTAssertEqual(railButton.midY, card.minY + 26)
        XCTAssertEqual(headerButton.midY, railButton.midY)
    }

    func test78ANewChatRoutesAtMinimumSidebarWidthWithTwoSimilarProjects() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let root = try disposablePath("sidebar-projects")
        let folders = ["North", "South"].map { root.appendingPathComponent("Trail Planning and Maintenance Notes \($0)") }
        let projects = try folders.map { folder in
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return try XCTUnwrap(NativeChatProjectReference.forFolder(folder, displayName: folder.lastPathComponent))
        }
        let (window, _, workspace, _) = try await hostedSidebar(sidebarWidth: Spectrum.Metric.sidebarMinimum) {
            workspace, library in
            workspace.nativeCloseIsProtected = { true }
            let gates = RecoveryTestGates()
            let owner = ProjectWindowStore(access: SelectedProjectMetadataAccess(gates: gates),
                reader: RecoveryReaderStub(label: "78a", gates: gates), budget: ProjectResourceBudget())
            workspace.projects = owner
            for (folder, project) in zip(folders, projects).reversed() {
                let savedChat = try await library.createThread(project: project)
                _ = try await library.rename(threadID: savedChat.id, expectedRevision: savedChat.revision,
                    title: "Existing chat in \(project.displayName)")
                owner.pickerCompleted(.success([folder]), request: try XCTUnwrap(owner.chooseFolder()))
                owner.rememberAccess = true
                owner.confirmConsent()
                await owner.waitForOpening()
                XCTAssertEqual(workspace.selectedChatProject, project, owner.errorMessage ?? "")
            }
        }
        defer { window.orderOut(nil); window.close() }
        XCTAssertEqual(workspace.selectedChatProject, projects[0])
        XCTAssertEqual(try sidebarCleanupMatchingAX(windowTitle: window.title,
            label: "Search chats", role: kAXButtonRole).count, 1)
        XCTAssertNil(try sidebarCleanupFindAX(windowTitle: window.title, label: "Search", role: kAXButtonRole))
        XCTAssertNotNil(try sidebarCleanupFindAX(windowTitle: window.title, label: "sidebar.chatLibraryActions"))
        let buttons = try sidebarCleanupMatchingAX(windowTitle: window.title, label: "New chat", role: kAXButtonRole)
            .map { (button: $0, top: try sidebarCleanupAXPosition($0).y) }
            .sorted { $0.top < $1.top }
        XCTAssertEqual(buttons.count, 2)
        let pencil = try XCTUnwrap(buttons.first?.button)
        let row = try XCTUnwrap(buttons.dropFirst().first?.button)
        let newChatCommand = try XCTUnwrap(WorkspaceCommands.commandDeckActions(for: workspace,
            openSettings: { _ in }, openNewWindow: {}).first { $0.title == "New Chat" && $0.shortcut == .newChat })
        XCTAssertTrue(newChatCommand.isEnabled)
        XCTAssertEqual(newChatCommand.shortcut?.hint, "⌘N")

        func press(_ button: AXUIElement) {
            XCTAssertEqual(AXUIElementPerformAction(button, kAXPressAction as CFString), .success)
        }
        func selectUsing(reusesCurrent: Bool = false, _ action: () -> Void) async throws -> NativeChatThreadRecord {
            let previousID = workspace.focusedChatThreadID
            action()
            for _ in 0..<300 {
                if !workspace.hasPendingChatCreation, let id = workspace.focusedChatThreadID,
                   reusesCurrent || id != previousID, let thread = workspace.recentChats.first(where: { $0.id == id }) {
                    return thread
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTFail("The requested chat did not become selected")
            throw NativeRuntimeError.timedOut
        }
        func projectButton(_ project: NativeChatProjectReference) throws -> AXUIElement {
            try XCTUnwrap(sidebarCleanupFindAX(windowTitle: window.title,
                label: "sidebar.projectCompose.\(project.key)", role: kAXButtonRole))
        }
        func projectValue(_ project: NativeChatProjectReference) throws -> String? {
            let element = try XCTUnwrap(sidebarCleanupFindAX(windowTitle: window.title,
                label: "sidebar.project.\(project.key)", role: kAXButtonRole))
            var value: CFTypeRef?
            let result = AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value)
            return result == .success ? value as? String : nil
        }
        func positionRelativeToChats(of thread: NativeChatThreadRecord) async throws -> CGFloat {
            for _ in 0..<100 {
                let rows = try sidebarCleanupMatchingAX(windowTitle: window.title,
                    label: "Chat: \(thread.title)", role: kAXButtonRole)
                for row in rows {
                    var value: CFTypeRef?
                    if AXUIElementCopyAttributeValue(row, kAXValueAttribute as CFString, &value) == .success,
                       value as? String == "Current chat" {
                        let headings = try sidebarCleanupMatchingAX(windowTitle: window.title, label: "Chats")
                            .map { try sidebarCleanupAXPosition($0) }
                        // The similarly named rail button lies to the left of the list heading.
                        let heading = try XCTUnwrap(headings.max { $0.x < $1.x })
                        return try sidebarCleanupAXPosition(row).y - heading.y
                    }
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTFail("The new chat must have a selected sidebar row")
            throw NativeRuntimeError.timedOut
        }

        let actions: [(String, () -> Void)] = [("Sidebar pencil", { press(pencil) }),
            ("Sidebar New chat row", { press(row) }), ("⌘N command", newChatCommand.run)]
        for ((name, action), project) in zip(actions, [projects[1], projects[0], projects[1]]) {
            let priorProject = try XCTUnwrap(workspace.selectedChatProject)
            XCTAssertNotEqual(priorProject, project)
            let compose = try projectButton(project)
            let projectChat = try await selectUsing { press(compose) }
            XCTAssertEqual(projectChat.project?.key, project.key)
            let projectY = try await positionRelativeToChats(of: projectChat)
            XCTAssertLessThan(projectY, 0)
            XCTAssertEqual(try projectValue(project), "Current project, expanded")
            XCTAssertEqual(try projectValue(priorProject), "Expanded")

            let chat = try await selectUsing { action() }
            XCTAssertNotEqual(chat.id, projectChat.id, "\(name) must not reuse the project's empty chat")
            XCTAssertNil(chat.project, "\(name) must create a chat outside the selected project")
            XCTAssertEqual(workspace.selectedChatProject, project)
            let chatY = try await positionRelativeToChats(of: chat)
            XCTAssertGreaterThan(chatY, 0, "\(name) must list the selected chat under Chats")
        }
        let current = try XCTUnwrap(workspace.focusedChatThreadID)
        let reused = try await selectUsing(reusesCurrent: true) { press(pencil) }
        XCTAssertEqual(reused.id, current, "New chat can reuse the untouched chat outside the project")
        let compose = try projectButton(projects[0])
        _ = try await selectUsing { press(compose) }
        for _ in 0..<300 where workspace.recentChats.contains(where: { $0.id == current }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(workspace.recentChats.contains { $0.id == current }, "Leaving the untouched chat removes its row")
    }

    func testNonFullSizeWindowKeepsTrafficLightsClearOfFirstControls() async throws {
        let (window, host, _, frames) = try await hostedSidebar(fullSize: false)
        defer { window.orderOut(nil); window.close() }
        XCTAssertFalse(window.styleMask.contains(.fullSizeContentView))
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            let traffic = try XCTUnwrap(window.standardWindowButton(button))
            let trafficBottom = traffic.convert(traffic.bounds, to: nil).minY
            for name in ["railFirst", "headerFirst"] {
                let first = try XCTUnwrap(frames.values[name])
                let firstTop = host.convert(NSPoint(x: first.midX,
                    y: host.isFlipped ? first.minY : host.bounds.height - first.minY), to: nil).y
                XCTAssertLessThan(firstTop, trafficBottom, "\(button): \(name) overlaps titlebar")
            }
        }
    }

    func testSidebarCardGeometryAtBothWidthsAndAppearances() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        for appearance: NSAppearance.Name in [.darkAqua, .aqua] {
            for width: CGFloat in [240, 520] {
                let (window, host, _, frames) = try await hostedSidebar(sidebarWidth: width,
                    appearance: appearance, minimumTitlebarHeight: 44)
                defer { window.orderOut(nil); window.close() }
                let card = try XCTUnwrap(frames.values["card"], "Missing sidebar card bounds")
                let first = try XCTUnwrap(frames.values["railFirst"])
                let cardLocalY = host.isFlipped ? card.minY : host.bounds.height - card.minY
                let cardTopInWindow = host.convert(NSPoint(x: card.minX, y: cardLocalY), to: nil).y
                XCTAssertEqual(window.frame.height - cardTopInWindow, 44)
                XCTAssertEqual(first.midY, card.minY + 26)
                XCTAssertEqual(card.minX, 52)
                XCTAssertEqual(card.width, width)

                let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: image)
                let scale = CGFloat(image.pixelsWide) / host.bounds.width
                // The cached host excludes the title bar, so the card anchor is already in bitmap coordinates.
                let bitmapCardTop = card.minY
                XCTAssertEqual(image.bitsPerSample, 8)
                let firstChannel = image.bitmapFormat.contains(.alphaFirst) ? 1 : 0
                XCTAssertGreaterThanOrEqual(image.samplesPerPixel, firstChannel + 3)
                guard image.samplesPerPixel >= firstChannel + 3 else { continue }
                func assertPixel(_ x: CGFloat, _ y: CGFloat, equals channel: Int, _ label: String) {
                    var samples = Array(repeating: 0, count: image.samplesPerPixel)
                    image.getPixel(&samples, atX: Int(x * scale), y: Int(y * scale))
                    XCTAssertEqual(Array(samples[firstChannel..<(firstChannel + 3)]),
                                   [channel, channel, channel], label)
                }
                let railChannel = appearance == .darkAqua ? 0x24 : 0xfc
                let cardChannel = appearance == .darkAqua ? 0x1d : 0xf6
                assertPixel(card.minX - 4, bitmapCardTop + 2, equals: railChannel, "Rail surface")
                // Sample on either side of the antialiased corner at both backing scales.
                assertPixel(card.minX + 1, bitmapCardTop + 1, equals: railChannel, "Rounded corner reveals rail")
                assertPixel(card.minX + 6, bitmapCardTop + 6, equals: cardChannel, "Inside the rounded corner")
                assertPixel(card.minX + 13, bitmapCardTop + 2, equals: cardChannel, "Card top")
                assertPixel(card.minX + 2, bitmapCardTop + 13, equals: cardChannel, "Card left edge")
            }
        }
    }

    private func hostedSidebar(fullSize: Bool = true, sidebarWidth: CGFloat = Spectrum.Metric.sidebarWidth,
                               appearance: NSAppearance.Name = .darkAqua,
                               minimumTitlebarHeight: CGFloat = 0,
                               configure: (WorkspaceStore, NativeChatLibraryService) async throws -> Void = { _, _ in }) async throws
        -> (NSWindow, NSHostingView<AnyView>, WorkspaceStore, SidebarDesignFrames) {
        let owner = LocalProfileID()
        let library = NativeChatLibraryService(ownerID: owner,
            profile: DesignVisualProfile(owner), storage: NativeChatThreadMemoryStorage())
        await library.load()
        let workspace = WorkspaceStore(makeChatRuntime: { DesignVisualRuntime() })
        workspace.bindChatLibrary(library)
        try await configure(workspace, library)
        let frames = SidebarDesignFrames()
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 700, height: 700),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Fusion Sidebar 285 \(UUID())"
        window.appearance = NSAppearance(named: appearance)
        if fullSize { WorkspaceRootView.configureWindowChrome(window) }
        if minimumTitlebarHeight > 0 {
            WorkspaceSidebarAccessory.install(in: window, visibility: .constant(.all),
                contentTopInset: Binding(get: { frames.titlebarInset }, set: { frames.titlebarInset = $0 }),
                minimumTitlebarHeight: minimumTitlebarHeight)
        }
        let host = NSHostingView(rootView: AnyView(HostedSidebarInsets(frames: frames) { SidebarView(workspace: workspace) }
            .frame(width: sidebarWidth + Spectrum.Metric.iconRailWidth, height: 700)
            .environment(library)
            .environment(NativeCodexSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false }))
            .environment(NativeClaudeSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false }))
            .environment(NativeConnectionStore())
            .overlayPreferenceValue(SidebarLayoutBounds.self) { anchors in
                GeometryReader { proxy in
                    let measured = anchors.mapValues { proxy[$0] }
                    Color.clear.onAppear { frames.values = measured }
                        .onChange(of: measured) { _, value in frames.values = value }
                }
                .allowsHitTesting(false)
            }))
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        host.layoutSubtreeIfNeeded()
        _ = window.accessibilityChildren()
        try await Task.sleep(for: .milliseconds(120))
        host.layoutSubtreeIfNeeded()
        addTeardownBlock { @MainActor in
            if let drain = workspace.finishNativeClose() { _ = await drain.value }
        }
        return (window, host, workspace, frames)
    }

    func testHostedWorkspaceFitsWideAndNarrowAndCanCaptureThemes() async throws {
        let captureRoot = try captureDirectory()
        let owner = LocalProfileID()
        let library = NativeChatLibraryService(ownerID: owner,
            profile: DesignVisualProfile(owner), storage: NativeChatThreadMemoryStorage())
        await library.load()
        let first = try await library.createThread()
        _ = try await library.rename(threadID: first.id, expectedRevision: first.revision,
            title: "Draft a release note")
        let disconnectedProject = try XCTUnwrap(NativeChatProjectReference.forFolder(
            try disposablePath("synthetic-unavailable-project"),
            displayName: "Synthetic invoice project with a deliberately long name"))
        let second = try await library.createThread(project: disconnectedProject)
        _ = try await library.rename(threadID: second.id, expectedRevision: second.revision,
            title: "Inspect source context")

        let workspace = WorkspaceStore(makeChatRuntime: { DesignVisualRuntime() })
        let gates = RecoveryTestGates()
        workspace.projects = ProjectWindowStore(access: RecoveryAccessStub(gates: gates),
            reader: RecoveryReaderStub(label: "design", gates: gates), budget: ProjectResourceBudget())
        workspace.nativeCloseIsProtected = { true }
        workspace.bindChatLibrary(library)
        workspace.requestPreset(.chatCode)
        addTeardownBlock { @MainActor in
            if let drain = workspace.finishNativeClose() { _ = await drain.value }
        }
        let chatID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .chat })?.id)
        let codeID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .code })?.id)
        workspace.selectChat(threadID: first.id)
        let chat = try XCTUnwrap(workspace.chatStore(for: chatID))
        chat.draft = "Summarize this synthetic workspace in one sentence."
        XCTAssertTrue(chat.send(), chat.errorMessage ?? "Synthetic chat did not start")
        for _ in 0..<100 where chat.isRunning { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(chat.isRunning)
        XCTAssertEqual(chat.messages.last?.content, DesignVisualRuntime.answer)
        chat.draft = "Review the selected code.\nKeep the original lines and explain the change."

        workspace.createNewFile(paneID: codeID)
        let buffer = try XCTUnwrap(workspace.projects?.editors.pane(paneID: codeID)?.selectedBuffer)
        try buffer.session.replaceText("func greet() -> String {\n    \"Hello, Fusion\"\n}\n")
        workspace.focus(chatID)

        let defaultsName = "FusionDesignVisual-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let models = NativeModelConnectionStore(preferences: DesignVisualPreferences(),
            vault: DesignVisualVault(), catalog: DesignVisualCatalog())
        await models.load()
        try await models.save(kind: .litellm, baseURL: "http://127.0.0.1:31031/v1",
            modelID: "Synthetic-coder", customContextLimit: 131_072, apiKeyUpdate: .unchanged)
        let selection = NativeChatModelSelectionStore(defaults: defaults)
        selection.load(local: models)
        try selection.selectProvider(.litellm)
        try selection.initializeLibrary(library)
        let codex = NativeCodexSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false })
        let claude = NativeClaudeSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false })
        let connection = NativeConnectionStore()

        // Keep both regions above their minimum widths in the two-pane scenes.
        // The retained-pane tests also exercise the narrower single-pane switcher.
        let sidebarWidth = Spectrum.Metric.sidebarWidth + Spectrum.Metric.iconRailWidth
        let narrowWidth = 825 + sidebarWidth
        for scene in [Scene(name: "wide-dark", width: 1512, height: 900, sidebar: sidebarWidth, appearance: .darkAqua),
                      Scene(name: "narrow-dark", width: narrowWidth, height: 700, sidebar: sidebarWidth, appearance: .darkAqua),
                      Scene(name: "wide-light", width: 1512, height: 900, sidebar: sidebarWidth, appearance: .aqua),
                      Scene(name: "disconnected-wide", width: 1512, height: 900, sidebar: sidebarWidth, appearance: .darkAqua),
                      Scene(name: "disconnected-narrow", width: narrowWidth, height: 700, sidebar: sidebarWidth, appearance: .darkAqua),
                      Scene(name: "disconnected-codex", width: narrowWidth, height: 700, sidebar: sidebarWidth, appearance: .darkAqua),
                      Scene(name: "disconnected-claude", width: narrowWidth, height: 700, sidebar: sidebarWidth, appearance: .darkAqua)] {
            if scene.name.hasPrefix("disconnected") {
                if chat.selectedThreadID != second.id {
                    workspace.selectChat(threadID: second.id)
                }
                for _ in 0..<100 where chat.selectedThreadID != second.id {
                    try await Task.sleep(for: .milliseconds(10))
                }
                XCTAssertEqual(chat.selectedThreadID, second.id)
                XCTAssertFalse(workspace.chatProjectMatchesSelection(paneID: chatID))
                XCTAssertTrue(workspace.canOpenProject(from: chat),
                    "\(scene.name): closed=\(workspace.isClosed), frozen=\(workspace.isInputFrozen), " +
                    "confirmation=\(workspace.hasPendingConfirmation), running=\(chat.isRunning), " +
                    "preparing=\(workspace.isPreparingChatProjectAccess(paneID: chatID)), " +
                    "projectPhase=\(String(describing: workspace.projects?.phase)), " +
                    "canChoose=\(workspace.projects?.canChooseFolder == true)")
                if scene.name == "disconnected-codex" || scene.name == "disconnected-claude" {
                    try selection.selectProvider(scene.name == "disconnected-codex" ? .codex : .claude,
                        for: .init(ownerID: owner, threadID: second.id))
                }
                chat.draft = "Review the selected code.\nKeep the original lines and explain the change."
            }
            let shell = HStack(spacing: 0) {
                SidebarView(workspace: workspace).frame(width: scene.sidebar)
                WorkspaceCanvasView(workspace: workspace)
            }
            .frame(width: scene.width, height: scene.height)
            .ignoresSafeArea(.container, edges: .top)
            .environment(library).environment(models).environment(selection)
            .environment(codex).environment(claude).environment(connection)
            .defaultAppStorage(defaults)
            let host = NSHostingView(rootView: shell)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: scene.width, height: scene.height),
                styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.title = "Fusion design fixture — synthetic content"
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: scene.appearance)
            WorkspaceRootView.configureWindowChrome(window)
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            defer { window.orderOut(nil); window.close() }
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(120))
            host.layoutSubtreeIfNeeded()

            let pane = try XCTUnwrap(descendants(host).compactMap { $0 as? NativePaneScrollView.PaneScrollContainer }.first)
            let chatHost = try XCTUnwrap(pane.paneHost(for: chatID))
            let codeHost = try XCTUnwrap(pane.paneHost(for: codeID))
            XCTAssertFalse(chatHost.isHidden)
            XCTAssertFalse(codeHost.isHidden)
            XCTAssertGreaterThanOrEqual(chatHost.frame.width, 350)
            XCTAssertGreaterThanOrEqual(codeHost.frame.width, NativeIDELayout.minimumEditorWidth)
            XCTAssertGreaterThanOrEqual(pane.convert(pane.bounds, to: host).minX, scene.sidebar - 2)
            XCTAssertTrue(host.bounds.insetBy(dx: -1, dy: -1).contains(pane.convert(pane.bounds, to: host)))
            XCTAssertTrue(pane.bounds.insetBy(dx: -1, dy: -1).contains(chatHost.convert(chatHost.bounds, to: pane)))
            XCTAssertTrue(pane.bounds.insetBy(dx: -1, dy: -1).contains(codeHost.convert(codeHost.bounds, to: pane)))
            let composer = try XCTUnwrap(descendants(chatHost).compactMap { $0 as? NSTextView }.first { $0.isEditable })
            XCTAssertTrue(pane.bounds.insetBy(dx: -1, dy: -1).contains(composer.convert(composer.visibleRect, to: pane)))
            XCTAssertNotNil(descendants(codeHost).first { $0 is NativeEditorTextView })
            XCTAssertTrue(pane.bounds.insetBy(dx: -1, dy: -1).contains(pane.workPanelTabBar.frame))
            if scene.name == "wide-dark" || scene.name == "wide-light" {
                try assertJoinedPanelEdges(in: pane)
            }
            if let captureRoot {
                let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: image)
                try XCTUnwrap(image.representation(using: .png, properties: [:]))
                    .write(to: captureRoot.appendingPathComponent(scene.name + ".png"))
                if scene.name == "wide-dark" || scene.name == "wide-light" {
                    pane.workPanelTabBar.setNewTabVisible(true)
                    host.layoutSubtreeIfNeeded()
                    XCTAssertTrue(pane.isNewTabPageVisible)
                    let page = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: page)
                    try XCTUnwrap(page.representation(using: .png, properties: [:]))
                        .write(to: captureRoot.appendingPathComponent(scene.name + "-new-tab.png"))
                    pane.workPanelTabBar.setNewTabVisible(false)
                    host.layoutSubtreeIfNeeded()
                }
            }
            XCTAssertEqual(chat.draft, "Review the selected code.\nKeep the original lines and explain the change.")
            XCTAssertEqual(buffer.document.text, "func greet() -> String {\n    \"Hello, Fusion\"\n}\n")
        }
    }

    private func assertJoinedPanelEdges(in pane: NativePaneScrollView.PaneScrollContainer) throws {
        let image = try XCTUnwrap(pane.bitmapImageRepForCachingDisplay(in: pane.bounds))
        pane.cacheDisplay(in: pane.bounds, to: image)
        let bar = pane.workPanelTabBar.frame
        let horizontalScale = CGFloat(image.pixelsWide) / pane.bounds.width
        let verticalScale = CGFloat(image.pixelsHigh) / pane.bounds.height
        func color(_ x: CGFloat, _ y: CGFloat) throws -> NSColor {
            try XCTUnwrap(image.colorAt(x: Int(x * horizontalScale), y: Int(y * verticalScale))?
                .usingColorSpace(.deviceRGB))
        }
        for y in [bar.maxY - 2, bar.maxY + 2] {
            for sampleY in [y, pane.bounds.height - y] {
                let center = try color(bar.midX, sampleY)
                for edgeX in [bar.minX + 4, bar.maxX - 4] {
                    let edge = try color(edgeX, sampleY)
                    XCTAssertEqual(edge.redComponent, center.redComponent, accuracy: 0.025,
                        "Work panel has a left or right notch at the header/body join")
                    XCTAssertEqual(edge.greenComponent, center.greenComponent, accuracy: 0.025)
                    XCTAssertEqual(edge.blueComponent, center.blueComponent, accuracy: 0.025)
                }
            }
        }
    }

    func testWindowChromeKeepsContentBelowTransparentTitlebar() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        WorkspaceRootView.configureWindowChrome(window)
        XCTAssertFalse(window.styleMask.contains(.fullSizeContentView))
        XCTAssertTrue(window.titlebarAppearsTransparent)
        XCTAssertEqual(window.titleVisibility, .hidden)
        XCTAssertEqual(window.backgroundColor, Spectrum.nativeRail)
        XCTAssertNil(window.toolbar, "SwiftUI owns the window toolbar")
        let close = try XCTUnwrap(window.standardWindowButton(.closeButton))
        XCTAssertLessThan(close.frame.midX, Spectrum.Metric.sidebarWidth)
    }

    private struct Scene {
        let name: String
        let width: CGFloat
        let height: CGFloat
        let sidebar: CGFloat
        let appearance: NSAppearance.Name
    }

    private func captureDirectory() throws -> URL? {
        guard let path = ProcessInfo.processInfo.environment["FUSION_DESIGN_CAPTURES"] else { return nil }
        let root = URL(fileURLWithPath: path).standardizedFileURL
        guard DisposableTestRoot.isCapturePath(root.path, prefix: "fusion-design-system-") else {
            throw XCTSkip("Captures require a dedicated disposable fusion-design-system directory")
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }

}

private struct HostedSidebarInsets<Content: View>: View {
    let frames: SidebarDesignFrames
    @ViewBuilder let content: () -> Content
    var body: some View { content().padding(.top, frames.titlebarInset) }
}

@MainActor @Observable private final class SidebarDesignFrames {
    var titlebarInset: CGFloat = 0
    var values: [String: CGRect] = [:]
}

private actor DesignVisualProfile: NativeDeviceProfileProviding {
    let owner: LocalProfileID
    private var sequence: UInt64 = 0
    init(_ owner: LocalProfileID) { self.owner = owner }
    func bootstrap() -> LocalProfileID { owner }
    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        sequence += 1
        return try NativeChatMutationID(sequence: sequence)
    }
}

private actor DesignVisualRuntime: LegacyPreparedTestRuntime {
    static let answer = "This is a synthetic chat and editor draft for visual review."
    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { stream in
            stream.yield(.completed(text: Self.answer, finishReason: "stop", usage: nil))
            stream.finish()
        }
    }
    func cancel(requestID: String) {}
}

@MainActor private final class DesignVisualPreferences: NativeModelPreferences {
    private var data: Data?
    func read() throws -> Data? { data }
    func write(_ value: Data) throws { data = value }
}

private struct DesignVisualVault: NativeModelCredentialVault {
    func load(kind: NativeLocalProviderKind, endpoint: String) async throws -> String? { nil }
    func save(_ value: String?, kind: NativeLocalProviderKind, endpoint: String) async throws {}
}

private struct DesignVisualCatalog: NativeModelCatalog {
    func models(kind: NativeLocalProviderKind, baseURL: String, apiKey: String?) async throws -> [String] { ["Synthetic-coder"] }
}
