import AppKit
import FusionCore
import SwiftUI
import XCTest
@testable import FusionMac

/// Drives the real sidebar with mouse events. Synthetic chats only.
@MainActor final class SidebarReorderInteractionTests: XCTestCase {
    func testChatTitleAndSectionActionsUseTheSidebarWidth() async throws {
        let captures = ProcessInfo.processInfo.environment["FUSION_SIDEBAR_LAYOUT_CAPTURES"].map {
            URL(fileURLWithPath: $0, isDirectory: true)
        }
        for (label, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            for width: CGFloat in [300, 480] {
                let sidebar = try await SidebarFixture(size: .init(width: width, height: 640),
                    looseTitles: ["Can you edit my article about restoring the old waterfront and share detailed notes?",
                                  "Budget notes"], includesProjects: false)
                defer { sidebar.close() }
                sidebar.window.appearance = NSAppearance(named: appearance)
                let id = try XCTUnwrap(sidebar.loose.last)
                sidebar.workspace.selectChat(threadID: id)
                try await sidebar.settle()
                let bitmap = try sidebar.bitmap()
                if let captures {
                    let url = captures.appendingPathComponent("\(label)-\(Int(width)).png")
                    try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url, options: .withoutOverwriting)
                }
                // ScrollView preferences do not cross all AppKit hosting boundaries.
                // Measure the actual ink in the fixed two-chat fixture instead.
                let title = try inkBounds(bitmap, width: width, rows: 250..<274, dark: appearance == .darkAqua)
                let header = try inkBounds(bitmap, width: width, rows: 182..<205, dark: appearance == .darkAqua)
                let toolbar = try inkBounds(bitmap, width: width, rows: 15..<36, dark: appearance == .darkAqua)
                print("Sidebar \(label) \(Int(width)): title ink \(title), heading/menu ink \(header)")
                XCTAssertGreaterThan(title.upperBound - title.lowerBound,
                                     (width - Spectrum.Metric.iconRailWidth) * 0.80)
                XCTAssertLessThanOrEqual(width - header.upperBound, 26)
                XCTAssertEqual(header.upperBound, toolbar.upperBound, accuracy: 1)
            }
        }
    }

    private func inkBounds(_ bitmap: NSBitmapImageRep, width: CGFloat, rows: Range<Int>, dark: Bool) throws -> ClosedRange<CGFloat> {
        let scale = CGFloat(bitmap.pixelsWide) / width
        let firstColumn = Int((Spectrum.Metric.iconRailWidth + 8) * scale)
        let scanRows = Int(CGFloat(rows.lowerBound) * scale)..<Int(CGFloat(rows.upperBound) * scale)
        let columns = (firstColumn..<bitmap.pixelsWide).filter { column in
            scanRows.contains { row in
                guard let color = bitmap.colorAt(x: column, y: row)?.usingColorSpace(.deviceRGB) else { return false }
                let brightness = (color.redComponent + color.greenComponent + color.blueComponent) / 3
                return dark ? brightness > 0.55 : brightness < 0.53
            }
        }
        let first = try XCTUnwrap(columns.first, "No sidebar ink in \(rows)")
        let last = try XCTUnwrap(columns.last)
        return CGFloat(first) / scale...CGFloat(last) / scale
    }

    func testDraggingReordersAndClickingDoesNot() async throws {
        let sidebar = try await SidebarFixture()
        defer { sidebar.close() }
        let loose = sidebar.loose, projects = sidebar.projects
        XCTAssertEqual(sidebar.library.sidebarOrder.order.projects, projects)

        try await sidebar.click("chatTitle:" + loose[2].uuidString)
        XCTAssertEqual(sidebar.workspace.focusedChatThreadID, loose[2], "A click still opens the chat")
        XCTAssertEqual(sidebar.looseOrder, loose, "A click must not move the chat")

        try await sidebar.drag("chatTitle:" + loose[2].uuidString, toTopOf: "chatTitle:" + loose[0].uuidString)
        XCTAssertEqual(sidebar.looseOrder, [loose[2], loose[0], loose[1]])
        XCTAssertEqual(sidebar.library.sidebarOrder.order.projects, projects)

        try await sidebar.drag("project:" + projects[2], toTopOf: "project:" + projects[0])
        XCTAssertEqual(sidebar.library.sidebarOrder.order.projects, [projects[2], projects[0], projects[1]])
        XCTAssertEqual(sidebar.looseOrder, [loose[2], loose[0], loose[1]])

        // A chat stays in its own list, wherever it is dropped.
        let before = sidebar.library.sidebarOrder.order
        try await sidebar.drag("chatTitle:" + loose[1].uuidString, toTopOf: "project:" + projects[2])
        XCTAssertEqual(sidebar.library.sidebarOrder.order, before)

        sidebar.workspace.chatSearchQuery = "Loose"
        try await sidebar.settle()
        try await sidebar.drag("chatTitle:" + loose[1].uuidString, toTopOf: "chatTitle:" + loose[2].uuidString)
        XCTAssertEqual(sidebar.library.sidebarOrder.order, before, "Search results are not a list to put in order")
    }

    func testOneClickOpensTheChatWithoutWaitingForAnotherClick() async throws {
        let sidebar = try await SidebarFixture()
        defer { sidebar.close() }
        let chat = sidebar.loose[1]
        try sidebar.clickImmediately("chatTitle:" + chat.uuidString)
        XCTAssertEqual(sidebar.workspace.focusedChatThreadID, chat)
    }

    func testRightClickStillOpensTheChatMenu() async throws {
        let sidebar = try await SidebarFixture()
        defer { sidebar.close() }
        let opened = expectation(description: "Chat row context menu opened")
        let actions = try await sidebar.contextMenuActions("chatTitle:" + sidebar.loose[1].uuidString) {
            opened.fulfill()
        }
        await fulfillment(of: [opened], timeout: 1)
        XCTAssertTrue(actions.contains("Rename…"))
        XCTAssertTrue(actions.contains("Delete…"))
    }

    func testModifierClicksKeepSeveralChatsSelectedWithoutOpeningThem() async throws {
        let sidebar = try await SidebarFixture(includesProjects: false)
        defer { sidebar.close() }
        let current = sidebar.workspace.focusedChatThreadID
        let chats = sidebar.loose
        sidebar.workspace.beginChatSelection()
        try await sidebar.settle()
        try await sidebar.click("chatTitle:" + chats[0].uuidString, modifiers: .command)
        XCTAssertEqual(sidebar.workspace.selectedChatIDs, [chats[0]], "Command-click selects the first visible chat")
        try await sidebar.click("chatTitle:" + chats[1].uuidString, modifiers: .shift)
        XCTAssertEqual(sidebar.workspace.selectedChatIDs, [chats[0], chats[1]])
        XCTAssertEqual(sidebar.workspace.focusedChatThreadID, current)
        XCTAssertNil(sidebar.workspace.pendingChatRename)
    }

    func testOpeningOrCreatingAChatUnfoldsItsProject() async throws {
        let sidebar = try await SidebarFixture()
        defer { sidebar.close() }
        let key = try XCTUnwrap(sidebar.projects.first)
        let thread = try XCTUnwrap(sidebar.library.threads.first { $0.project?.key == key })
        let project = try XCTUnwrap(thread.project)
        let projectRow = "project:" + key
        let chatRow = "chatTitle:" + thread.id.uuidString

        try await sidebar.click(projectRow)
        XCTAssertFalse(sidebar.hasFrame(chatRow))
        sidebar.workspace.selectChat(threadID: thread.id)
        try await sidebar.settle()
        XCTAssertEqual(sidebar.workspace.focusedChatThreadID, thread.id)
        XCTAssertTrue(sidebar.hasFrame(chatRow))

        try await sidebar.click(projectRow)
        XCTAssertFalse(sidebar.hasFrame(chatRow))
        sidebar.workspace.createChat(in: project)
        try await sidebar.settle()
        let created = try XCTUnwrap(sidebar.workspace.focusedChatThreadID)
        XCTAssertNotEqual(created, thread.id)
        XCTAssertEqual(sidebar.library.thread(id: created)?.project?.key, key)
        XCTAssertTrue(sidebar.hasFrame("chatTitle:" + created.uuidString))
    }

    func testDoubleClickStartsInlineRenameWithoutMovingChat() async throws {
        let sidebar = try await SidebarFixture()
        defer { sidebar.close() }
        let originalOrder = sidebar.looseOrder
        let chat = sidebar.loose[1]

        try await sidebar.doubleClick("chatTitle:" + chat.uuidString)

        XCTAssertEqual(sidebar.workspace.pendingChatRename?.threadID, chat)
        XCTAssertEqual(sidebar.looseOrder, originalOrder)
    }

    /// Draws the sidebar at rest, during a drag and with the removal question, in light and dark.
    func testCaptureTheSidebar() async throws {
        guard let path = ProcessInfo.processInfo.environment["FUSION_SIDEBAR_CAPTURES"], path.hasPrefix("/Volumes/") else {
            throw XCTSkip("Set FUSION_SIDEBAR_CAPTURES to a private folder on a mounted volume.")
        }
        let root = URL(fileURLWithPath: "/private/tmp/fusion-sidebar-captures-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        defer { NativeAccentStore.shared.choose(.standard) }
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let owner = LocalProfileID(), mode = name == .aqua ? "light" : "dark"
            let sidebar = try await SidebarFixture(storage: NativeChatFolderThreadStorage(
                rootURL: root.appendingPathComponent(mode), owner: owner), owner: owner)
            defer { sidebar.close() }
            sidebar.window.appearance = NSAppearance(named: name)
            sidebar.workspace.selectChat(threadID: sidebar.loose[1])
            try await sidebar.settle()
            func save(_ view: NSView?, _ title: String) throws {
                let view = try XCTUnwrap(view)
                let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bitmap)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    .write(to: URL(fileURLWithPath: path).appendingPathComponent("\(title)-\(mode).png"))
            }
            try save(sidebar.window.contentView, "sidebar")
            for accent in [NativeAccentColor.preset(.violet), .preset(.orange)] {
                NativeAccentStore.shared.choose(accent)
                try await sidebar.settle()
                try save(sidebar.window.contentView, "sidebar-\(accent.stored ?? "")")
            }
            NativeAccentStore.shared.choose(.standard)
            try await sidebar.settle()
            try await sidebar.drag("project:" + sidebar.projects[2], toTopOf: "project:" + sidebar.projects[1], release: false)
            try save(sidebar.window.contentView, "drag-project")
            try sidebar.release()
            try await sidebar.settle()
            try await sidebar.drag("chatTitle:" + sidebar.loose[2].uuidString, toTopOf: "chatTitle:" + sidebar.loose[1].uuidString, release: false)
            try save(sidebar.window.contentView, "drag-chat")
            try sidebar.release()
            try await sidebar.settle()
            let empty = try XCTUnwrap(NativeChatProjectReference.forFolder(URL(fileURLWithPath: "/tmp/Empty shelf"), displayName: "Empty shelf"))
            sidebar.library.sidebarOrder.update { $0.admit(empty) }
            try await sidebar.settle()
            try save(sidebar.window.contentView, "empty-project")
            let project = try XCTUnwrap(sidebar.workspace.recentChats.compactMap(\.project).first)
            sidebar.workspace.requestProjectRemoval(project)
            try await Task.sleep(for: .seconds(1))
            try save(sidebar.window.attachedSheet?.contentView?.superview, "remove")
            if let sheet = sidebar.window.attachedSheet { sidebar.window.endSheet(sheet) }
            try await sidebar.settle()
        }
    }
}

@MainActor final class SidebarFixture {
    let library: NativeChatLibraryService
    let workspace: WorkspaceStore
    let window: NSWindow
    private(set) var loose: [UUID] = []
    private(set) var projects: [String] = []
    private let frames = Frames()
    private let host: NSView
    private var lastPoint = CGPoint.zero

    private final class Frames { var values: [String: CGRect] = [:] }

    var looseOrder: [UUID] { workspace.recentChats.filter { $0.project == nil }.map(\.id) }

    init(storage: (any NativeChatThreadStoring)? = nil, owner: LocalProfileID = LocalProfileID(),
         size: NSSize = .init(width: 300, height: 640),
         looseTitles: [String] = ["Loose three", "Loose two", "Loose one"],
         includesProjects: Bool = true) async throws {
        _ = NSApplication.shared
        let library = NativeChatLibraryService(ownerID: owner, profile: SidebarOrderProfile(owner),
                                               storage: storage ?? NativeChatThreadMemoryStorage())
        await library.load()
        func add(_ title: String, _ project: NativeChatProjectReference? = nil) async throws -> UUID {
            let thread = try await library.createThread(project: project)
            _ = try await library.rename(threadID: thread.id, expectedRevision: thread.revision, title: title)
            return thread.id
        }
        let projectTitles = includesProjects ? [("Field notes", ["Soil samples", "Rain gauge"]),
            ("Harbor map", ["Tide table"]), ("Paper lantern", ["Folding guide", "Wire frame"])] : []
        for (name, chats) in projectTitles {
            let project = try XCTUnwrap(NativeChatProjectReference.forFolder(
                URL(fileURLWithPath: "/private/tmp/fusion-sidebar-fixture/\(name)"), displayName: name))
            projects.insert(project.key, at: 0)
            for chat in chats { _ = try await add(chat, project) }
        }
        for title in looseTitles { loose.insert(try await add(title), at: 0) }
        let workspace = WorkspaceStore(makeChatRuntime: { SidebarOrderRuntime() })
        workspace.bindChatLibrary(library)
        self.library = library; self.workspace = workspace

        let frames = frames
        let host = NSHostingView(rootView: SidebarView(workspace: workspace)
            .environment(library).environment(NativeConnectionStore())
            .environment(NativeCodexSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false }))
            .environment(NativeClaudeSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false }))
            .overlayPreferenceValue(SidebarLayoutBounds.self) { anchors in
                GeometryReader { proxy in
                    let measured = anchors.mapValues { proxy[$0] }
                    Color.clear.onAppear { frames.values = measured }
                        .onChange(of: measured) { _, value in frames.values = value }
                }.allowsHitTesting(false)
            }
            .frame(width: size.width, height: size.height))
        host.sizingOptions = []
        self.host = host
        window = NSWindow(contentRect: .init(origin: .init(x: 40, y: 40), size: size), styleMask: [.titled],
                          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        try await settle()
    }

    func close() { window.orderOut(nil); window.close() }

    func settle() async throws {
        for _ in 0..<4 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    func hasFrame(_ key: String) -> Bool { frames.values[key] != nil }

    private func frame(_ key: String) throws -> CGRect { try XCTUnwrap(frames.values[key], "No row for \(key)") }

    func bitmap() throws -> NSBitmapImageRep {
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return bitmap
    }

    private func send(_ type: NSEvent.EventType, _ point: CGPoint, clickCount: Int = 1,
                      modifiers: NSEvent.ModifierFlags = []) throws {
        let location = NSPoint(x: point.x, y: host.bounds.height - point.y)
        window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: clickCount, pressure: type == .leftMouseUp || type == .rightMouseUp ? 0 : 1)))
    }

    func clickImmediately(_ key: String, modifiers: NSEvent.ModifierFlags = []) throws {
        let frame = try frame(key), point = CGPoint(x: frame.minX + 12, y: frame.midY)
        try send(.leftMouseDown, point, modifiers: modifiers)
        try send(.leftMouseUp, point, modifiers: modifiers)
    }

    func click(_ key: String, modifiers: NSEvent.ModifierFlags = []) async throws {
        try clickImmediately(key, modifiers: modifiers)
        try await settle()
    }

    func contextMenuActions(_ key: String, didOpen: @escaping () -> Void) async throws -> [String] {
        let row = try frame(key), point = CGPoint(x: row.minX + 12, y: row.midY)
        let evidence = SidebarContextMenuEvidence()
        let listener = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification,
            object: nil, queue: .main) { note in
                MainActor.assumeIsolated {
                    guard let menu = note.object as? NSMenu,
                          menu.items.contains(where: { $0.title == "Rename…" }) else { return }
                    evidence.actions = menu.items.map(\.title)
                    didOpen()
                    let close = Timer(timeInterval: 0, repeats: false) { [weak menu] _ in
                        MainActor.assumeIsolated { menu?.cancelTrackingWithoutAnimation() }
                    }
                    RunLoop.main.add(close, forMode: .common)
                }
            }
        defer { NotificationCenter.default.removeObserver(listener) }
        try send(.rightMouseDown, point)
        try send(.rightMouseUp, point)
        try await settle()
        return evidence.actions
    }

    func doubleClick(_ key: String) async throws {
        let row = try frame(key), point = CGPoint(x: row.minX + 12, y: row.midY)
        try send(.leftMouseDown, point)
        try send(.leftMouseUp, point)
        try send(.leftMouseDown, point, clickCount: 2)
        try send(.leftMouseUp, point, clickCount: 2)
        try await settle()
    }

    func release() throws { try send(.leftMouseUp, lastPoint) }

    func drag(_ key: String, toTopOf target: String, release: Bool = true) async throws {
        let from = try frame(key), to = try frame(target)
        let start = CGPoint(x: from.minX + 12, y: from.midY), end = CGPoint(x: start.x, y: to.minY + 2)
        try send(.leftMouseDown, start)
        for step in 1...8 {
            try send(.leftMouseDragged, .init(x: start.x, y: start.y + (end.y - start.y) * CGFloat(step) / 8))
            try await Task.sleep(for: .milliseconds(10))
        }
        lastPoint = end
        if release { try self.release() }
        try await settle()
    }
}


@MainActor private final class SidebarContextMenuEvidence {
    var actions: [String] = []
}
