#if FUSION_VISUAL_QA_PROFILE
import AppKit
import FusionCore
import SwiftUI

/// Builds a disposable conversation through the normal local chat writer for visual QA.
@MainActor
struct Native78AVisualEvidence: ViewModifier {
    private static let memoryFolder = NativeQAProfile.configuration.root.appendingPathComponent("Trail Vault", isDirectory: true)
    static let memoryBookmarks = NativeMemoryGalaxyBookmarks(
        defaults: UserDefaults(suiteName: "fusion.visual-qa.memory.\(UUID().uuidString)") ?? .standard,
        scope: FixtureMemoryScope(url: memoryFolder))

    let workspace: WorkspaceStore
    @Environment(NativeChatLibraryService.self) private var library
    @Environment(\.openWindow) private var openWindow
    @State private var attempted = false

    private enum Screen: String {
        case sidebar, project, settings, recovery, shortcuts
        case sideChat = "side-chat"
        case sideChatDeck = "side-chat-deck"
        case memoryVault = "memory-vault"
        case memoryGalaxy = "memory-galaxy"
        case pickerStrip = "picker-strip"
        case messageStrip = "message-strip"
    }

    func body(content: Content) -> some View {
        content.task {
            guard !attempted, let requested = ProcessInfo.processInfo.environment["FUSION_QA_78A_SCREEN"],
                  let screen = Screen(rawValue: requested) else { return }
            attempted = true
            do {
                try await prepare(screen)
            } catch {
                FileHandle.standardError.write(Data("Visual QA fixture failed for \(screen.rawValue): \(error)\n".utf8))
            }
        }
    }

    private func prepare(_ screen: Screen) async throws {
        let window = try await waitForWindow { $0.isVisible && !$0.isSheet }
        window.setContentSize(NSSize(width: 1200, height: 760))
        if screen == .settings {
            openWindow(id: FusionSettingsView.windowID)
            let settings = try await waitForWindow { $0.isVisible && $0.title == FusionSettingsView.windowTitle }
            if ProcessInfo.processInfo.environment["FUSION_QA_78C_SETTINGS_PROBE"] == "1" {
                try await probeSettingsClose(settings)
            } else {
                settings.setContentSize(NSSize(width: 920, height: 740))
                try await capture(settings, screen: screen)
            }
            return
        }

        if screen == .shortcuts {
            try await captureDeck(in: window, screen: screen)
            return
        }

        if screen == .memoryVault || screen == .memoryGalaxy {
            for _ in 0..<80 where !workspace.canUseChatLibrary {
                try await Task.sleep(for: .milliseconds(100))
            }
            guard workspace.canUseChatLibrary else { throw FixtureError.unavailable("chat library") }
            try await prepareMemoryVault()
            workspace.select(.memory)
            try await capture(window, screen: screen)
            return
        }

        for _ in 0..<80 where !workspace.canUseChatLibrary {
            try await Task.sleep(for: .milliseconds(100))
        }
        guard workspace.canUseChatLibrary else { throw FixtureError.unavailable("chat library") }
        let fixtureRoot = NativeQAProfile.configuration.root.appendingPathComponent("Visual Fixtures", isDirectory: true)
        let north = fixtureRoot.appendingPathComponent("Trail Notes North", isDirectory: true)
        let south = fixtureRoot.appendingPathComponent("Trail Notes South", isDirectory: true)
        for folder in [north, south] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        guard let northReference = NativeChatProjectReference.forFolder(north, displayName: north.lastPathComponent),
              let southReference = NativeChatProjectReference.forFolder(south, displayName: south.lastPathComponent) else {
            throw FixtureError.unavailable("fixture folder identities")
        }
        _ = try await chat("Spring route notes", in: northReference)
        let projectChat = try await chat("Distance labels", in: southReference)
        let global = try await chat(screen == .recovery ? "Finish the distance formatter" : "Format trail distances")
        try await seedResponse(in: global, interrupted: screen == .recovery)

        if screen == .project {
            try await selectFixtureFolder(south, below: fixtureRoot)
            try await seedResponse(in: projectChat, interrupted: false)
            workspace.selectChat(threadID: projectChat.id)
        } else {
            workspace.selectChat(threadID: global.id)
        }
        try await Task.sleep(for: .milliseconds(350))

        if screen == .sideChatDeck {
            try await captureDeck(in: window, screen: screen)
            return
        }

        if screen == .sideChat {
            let pane = workspace.layout.workPanel.primaryPaneID
            for _ in 0..<30 where !workspace.canOpenSideChat(from: pane) {
                try await Task.sleep(for: .milliseconds(100))
            }
            guard let opening = workspace.openSideChat(from: pane) else {
                throw FixtureError.unavailable("side chat admission")
            }
            await opening.value
            guard workspace.sideChat != nil else { throw FixtureError.unavailable("side chat presentation") }
        }
        if screen == .pickerStrip {
            try await capturePickerStrip(in: window)
            return
        }

        if screen == .messageStrip {
            try await captureMessageStrip(in: window, thread: global)
            return
        }

        try await capture(window, screen: screen)
    }

    private func captureDeck(in window: NSWindow, screen: Screen) async throws {
        let actions = WorkspaceCommands.commandDeckActions(for: workspace, openSettings: { _ in }, openNewWindow: {})
        let deck = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 460, height: 490), styleMask: [.titled],
                           backing: .buffered, defer: false)
        deck.title = "Command Deck"
        deck.appearance = window.effectiveAppearance
        deck.contentViewController = NSHostingController(rootView:
            WorkspaceCommandDeckView(actions: actions, select: { _ in }, cancel: {}))
        deck.orderFront(nil)
        defer { deck.orderOut(nil) }
        try await capture(deck, screen: screen)
    }

    private func prepareMemoryVault() async throws {
        let folder = Self.memoryFolder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (name, text) in [
            ("Trail Notes.md", "# Trail Notes\n\nPlan the next hike from [[Spring Routes]]. Review the [[Distance Guide]] before marking the map."),
            ("Spring Routes.md", "# Spring Routes\n\nThe north trail is the first spring outing. See [[Distance Guide]] for pacing."),
            ("Distance Guide.md", "# Distance Guide\n\nMark routes in kilometres and record elapsed walking time in [[Trail Notes]]."),
        ] {
            try text.write(to: folder.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        let bookmarks = Self.memoryBookmarks
        let intent = bookmarks.beginIntent(library.ownerID)
        _ = try await bookmarks.rememberPickedFolder(folder, profile: library.ownerID, intent: intent)
    }

    private struct FixtureMemoryScope: SecurityScopedBookmarking {
        let url: URL
        private let bookmark = Data("visual-qa-trail-vault".utf8)
        func start(_ url: URL) -> Bool { url == self.url }
        func stop(_ url: URL) {}
        func createReadOnly(_ url: URL) throws -> Data {
            guard start(url) else { throw FixtureError.unavailable("Memory fixture scope") }
            return bookmark
        }
        func createReadWrite(_ url: URL) throws -> Data { try createReadOnly(url) }
        func resolve(_ data: Data) throws -> ProjectBookmarkResolution {
            guard data == bookmark else { throw FixtureError.unavailable("Memory fixture bookmark") }
            return .init(url: url, isStale: false)
        }
    }

    private func selectFixtureFolder(_ folder: URL, below fixtureRoot: URL) async throws {
        let budget = ProjectResourceBudget()
        let access = ProjectAccessService(
            storage: ProjectGrantStorage(rootURL: fixtureRoot.appendingPathComponent("Metadata"), budget: budget),
            bookmarks: FixtureFolderScope(folder: folder), budget: budget, profileID: library.ownerID)
        let projects = ProjectWindowStore(access: access, reader: LocalDirectoryReader(budget: budget), budget: budget)
        workspace.projects = projects
        guard let request = projects.chooseFolder() else { throw FixtureError.unavailable("folder chooser") }
        projects.pickerCompleted(.success([folder]), request: request)
        projects.rememberAccess = false
        projects.confirmConsent()
        await projects.waitForOpening()
        guard projects.selection != nil else {
            throw FixtureError.unavailable(projects.errorMessage ?? "fixture folder selection")
        }
    }

    /// The QA fixture owns one synthetic folder. It does not create bookmarks
    /// or provide authority to connect a user folder.
    private struct FixtureFolderScope: SecurityScopedBookmarking {
        let folder: URL
        func start(_ url: URL) -> Bool { url == folder }
        func stop(_ url: URL) {}
        func createReadOnly(_ url: URL) throws -> Data { throw FixtureError.unavailable("saved fixture scope") }
        func createReadWrite(_ url: URL) throws -> Data { throw FixtureError.unavailable("saved fixture scope") }
        func resolve(_ data: Data) throws -> ProjectBookmarkResolution { throw FixtureError.unavailable("saved fixture scope") }
    }

    private func chat(_ title: String, in project: NativeChatProjectReference? = nil) async throws -> NativeChatThreadRecord {
        if let existing = library.search(title).first(where: { $0.title == title && $0.project == project }) {
            try await library.hydrateFolderThread(existing.id)
            guard let hydrated = library.thread(id: existing.id) else {
                throw FixtureError.unavailable("saved fixture chat")
            }
            return hydrated
        }
        let thread = try await library.createThread(project: project)
        return try await library.rename(threadID: thread.id, expectedRevision: thread.revision, title: title)
    }

    private func seedResponse(in thread: NativeChatThreadRecord, interrupted: Bool) async throws {
        guard thread.executions.isEmpty else { return }
        let provider = NativeLocalModelProvider(kind: .custom, providerId: "qa-local", modelId: NativeQAProfile.modelID,
                                                baseUrl: "http://127.0.0.1:1/v1")
        let owner = NativeChatRunOwner(paneID: UUID(), threadID: thread.id, selectionGeneration: 1,
                                      requestID: UUID().uuidString)
        try library.reserveRun(owner)
        defer { library.releaseRun(owner) }
        _ = try await library.beginExecution(prompt: "Give trail distances a consistent format in kilometres.",
            userMessageID: UUID(), assistantMessageID: UUID(), provider: provider, owner: owner)
        let body = """
        Format the number when you show it, so the underlying distance remains numeric.

        ```swift
        func distanceLabel(_ distance: Double) -> String {
            "\\(distance.formatted()) km"
        }
        ```
        """
        if interrupted {
            _ = try library.admitResponseDelta(body, owner: owner)
            _ = try await library.terminalizeExecution(owner: owner, status: .error, failureCode: .providerOutputIncomplete)
        } else {
            _ = try await library.completeExecution(text: body, finishReason: "synthetic", usage: nil, owner: owner)
        }
    }

    private func waitForWindow(_ matches: (NSWindow) -> Bool) async throws -> NSWindow {
        for _ in 0..<80 {
            if let window = NSApp.windows.first(where: matches) { return window }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw FixtureError.unavailable("QA window")
    }

    /// Exercise the production Settings scene. This intentionally reports failure as data so
    /// the same probe can run against a pre-fix candidate without aborting visual QA.
    private func probeSettingsClose(_ window: NSWindow) async throws {
        let env = ProcessInfo.processInfo.environment
        let width = Int(env["FUSION_QA_78C_SETTINGS_WIDTH"] ?? "") ?? 720
        guard [720, 840, 1024].contains(width) else { throw FixtureError.unavailable("QA Settings width") }
        window.setContentSize(NSSize(width: width, height: 560))
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(300))
        let button = window.standardWindowButton(.closeButton)
        let nativeClose = button != nil && button?.isHidden == false && button?.isEnabled == true
        let before = "SETTINGS_CLOSE_QA width=\(width) appearance=\(window.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? "dark" : "light") active=\(NSApp.isActive) key=\(window.isKeyWindow) closable=\(window.styleMask.contains(.closable)) nativeClose=\(nativeClose)"
        FileHandle.standardError.write(Data((before + "\n").utf8))

        let action = env["FUSION_QA_78C_SETTINGS_ACTION"] ?? "all"
        guard ["all", "inspect", "commandW", "escape", "nativeButton"].contains(action) else {
            throw FixtureError.unavailable("QA Settings action")
        }
        if action == "inspect" || action == "all" { try await captureSettingsWindow(window, width: width) }
        var current = window
        for (name, characters, code, modifiers) in [
            ("commandW", "w", UInt16(13), NSEvent.ModifierFlags.command),
            ("escape", "\u{1b}", UInt16(53), NSEvent.ModifierFlags()),
        ] where action == "all" || action == name {
            current.makeKeyAndOrderFront(nil)
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: current.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) else {
                throw FixtureError.unavailable("QA key event")
            }
            NSApp.postEvent(event, atStart: true)
            try await Task.sleep(for: .milliseconds(200))
            let closed = !current.isVisible
            FileHandle.standardError.write(Data("SETTINGS_CLOSE_QA \(name)Closed=\(closed)\n".utf8))
            if closed {
                openWindow(id: FusionSettingsView.windowID)
                current = try await waitForWindow { $0.isVisible && $0.title == FusionSettingsView.windowTitle }
                current.setContentSize(NSSize(width: width, height: 560))
            }
        }
        if action == "all" || action == "nativeButton" {
            current.makeKeyAndOrderFront(nil)
            current.standardWindowButton(.closeButton)?.performClick(nil)
            try await Task.sleep(for: .milliseconds(200))
            let closed = !current.isVisible
            FileHandle.standardError.write(Data("SETTINGS_CLOSE_QA nativeButtonClosed=\(closed)\n".utf8))
        }
    }

    private func captureSettingsWindow(_ window: NSWindow, width: Int) async throws {
        try await Task.sleep(for: .milliseconds(350))
        guard let content = window.contentView else { throw FixtureError.unavailable("Settings window pixels") }
        let frame = content.superview ?? content
        frame.layoutSubtreeIfNeeded()
        frame.displayIfNeeded()
        let bounds = frame.bounds
        guard let bitmap = frame.bitmapImageRepForCachingDisplay(in: bounds) else {
            throw FixtureError.unavailable("Settings window pixels")
        }
        frame.cacheDisplay(in: bounds, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else {
            throw FixtureError.unavailable("Settings window pixels")
        }
        let appearance = window.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? "dark" : "light"
        let target = NativeQAProfile.configuration.root.appendingPathComponent("settings-close-\(width)-\(appearance).png")
        try data.write(to: target, options: .withoutOverwriting)
        FileHandle.standardError.write(Data("SETTINGS_CLOSE_QA screenshot=\(target.lastPathComponent) frameHeight=\(bounds.height) contentHeight=\(content.bounds.height)\n".utf8))
    }

    private func capturePickerStrip(in window: NSWindow) async throws {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(450))
        let appearance = appearanceName(for: window)
        try writeWindowFrame(window, name: "picker-frame-0-\(appearance).png", includeSheet: true)
        workspace.requestFocusedChatModelChooser()
        let delaysMs: [UInt64] = [30, 45, 50, 55, 70, 120]
        for (index, delay) in delaysMs.enumerated() {
            try await Task.sleep(for: .milliseconds(delay))
            try writeWindowFrame(window, name: "picker-frame-\(index + 1)-\(appearance).png", includeSheet: true)
        }
        try Data("ok\n".utf8).write(
            to: NativeQAProfile.configuration.root.appendingPathComponent("picker-strip-\(appearance).done"),
            options: .withoutOverwriting
        )
    }

    private func captureMessageStrip(in window: NSWindow, thread: NativeChatThreadRecord) async throws {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(450))
        let appearance = appearanceName(for: window)
        try writeWindowFrame(window, name: "message-frame-0-\(appearance).png", includeSheet: false)
        let provider = NativeLocalModelProvider(kind: .custom, providerId: "qa-local", modelId: NativeQAProfile.modelID,
                                                baseUrl: "http://127.0.0.1:1/v1")
        let owner = NativeChatRunOwner(paneID: UUID(), threadID: thread.id, selectionGeneration: 1,
                                      requestID: UUID().uuidString)
        try library.reserveRun(owner)
        defer { library.releaseRun(owner) }
        _ = try await library.beginExecution(
            prompt: "Add a helper for elevation gain in metres.",
            userMessageID: UUID(), assistantMessageID: UUID(), provider: provider, owner: owner)
        try await Task.sleep(for: .milliseconds(25))
        try writeWindowFrame(window, name: "message-frame-1-\(appearance).png", includeSheet: false)
        try await Task.sleep(for: .milliseconds(45))
        try writeWindowFrame(window, name: "message-frame-2-\(appearance).png", includeSheet: false)
        try await Task.sleep(for: .milliseconds(55))
        try writeWindowFrame(window, name: "message-frame-3-\(appearance).png", includeSheet: false)
        _ = try await library.completeExecution(
            text: "Use `\"+\\(Int(metres.rounded())) m\"` so climbs display with a leading sign.",
            finishReason: "synthetic", usage: nil, owner: owner)
        try await Task.sleep(for: .milliseconds(35))
        try writeWindowFrame(window, name: "message-frame-4-\(appearance).png", includeSheet: false)
        try await Task.sleep(for: .milliseconds(70))
        try writeWindowFrame(window, name: "message-frame-5-\(appearance).png", includeSheet: false)
        try await Task.sleep(for: .milliseconds(140))
        try writeWindowFrame(window, name: "message-frame-6-\(appearance).png", includeSheet: false)
        try Data("ok\n".utf8).write(
            to: NativeQAProfile.configuration.root.appendingPathComponent("message-strip-\(appearance).done"),
            options: .withoutOverwriting
        )
    }

    private func appearanceName(for window: NSWindow) -> String {
        window.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? "dark" : "light"
    }

    private func writeWindowFrame(_ window: NSWindow, name: String, includeSheet: Bool) throws {
        guard let content = window.contentView else { throw FixtureError.unavailable("window pixels") }
        let surface = content.superview ?? content
        surface.layoutSubtreeIfNeeded()
        surface.displayIfNeeded()
        let bounds = surface.bounds
        guard let bitmap = surface.bitmapImageRepForCachingDisplay(in: bounds) else {
            throw FixtureError.unavailable("window pixels")
        }
        surface.cacheDisplay(in: bounds, to: bitmap)
        if includeSheet, let sheet = window.attachedSheet, let sheetContent = sheet.contentView {
            let sheetSurface = sheetContent.superview ?? sheetContent
            sheetSurface.layoutSubtreeIfNeeded()
            sheetSurface.displayIfNeeded()
            if let sheetBitmap = sheetSurface.bitmapImageRepForCachingDisplay(in: sheetSurface.bounds),
               let ctx = NSGraphicsContext(bitmapImageRep: bitmap) {
                sheetSurface.cacheDisplay(in: sheetSurface.bounds, to: sheetBitmap)
                let sheetOriginX = sheet.frame.origin.x - window.frame.origin.x
                let sheetOriginY = sheet.frame.origin.y - window.frame.origin.y
                let dest = NSRect(x: sheetOriginX, y: sheetOriginY,
                                  width: sheet.frame.width, height: sheet.frame.height)
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = ctx
                ctx.cgContext.setAlpha(sheet.alphaValue)
                sheetBitmap.draw(in: dest)
                NSGraphicsContext.restoreGraphicsState()
            }
        }
        guard let data = bitmap.representation(using: .png, properties: [:]) else {
            throw FixtureError.unavailable("window pixels")
        }
        let target = NativeQAProfile.configuration.root.appendingPathComponent(name)
        try data.write(to: target, options: .withoutOverwriting)
    }

    private func capture(_ window: NSWindow, screen: Screen) async throws {
        try await Task.sleep(for: .milliseconds(650))
        guard let content = window.contentView else { throw FixtureError.unavailable("window pixels") }
        let surface = content.superview ?? content
        surface.layoutSubtreeIfNeeded()
        surface.displayIfNeeded()
        let bounds = surface.bounds
        guard let bitmap = surface.bitmapImageRepForCachingDisplay(in: bounds) else { throw FixtureError.unavailable("window pixels") }
        surface.cacheDisplay(in: bounds, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else { throw FixtureError.unavailable("window pixels") }
        let appearance = window.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? "dark" : "light"
        let target = NativeQAProfile.configuration.root.appendingPathComponent("\(screen.rawValue)-\(appearance).png")
        try data.write(to: target, options: .withoutOverwriting)
    }

    private enum FixtureError: Error { case unavailable(String) }
}
#endif
