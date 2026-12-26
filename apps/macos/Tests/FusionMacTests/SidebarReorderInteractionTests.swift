import AppKit
import FusionCore
import SwiftUI
import XCTest
@testable import FusionMac

/// Drives the real sidebar with mouse events. Synthetic chats only.
@MainActor final class SidebarReorderInteractionTests: XCTestCase {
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

    /// Draws the sidebar at rest, during a drag and with the removal question, in light and dark.
    func testCaptureTheSidebar() async throws {
        guard let path = ProcessInfo.processInfo.environment["FUSION_SIDEBAR_CAPTURES"], path.hasPrefix("/"), path != "/" else {
            throw XCTSkip("Set FUSION_SIDEBAR_CAPTURES to a private folder.")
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
         size: NSSize = .init(width: 300, height: 640)) async throws {
        _ = NSApplication.shared
        let library = NativeChatLibraryService(ownerID: owner, profile: SidebarOrderProfile(owner),
                                               storage: storage ?? NativeChatThreadMemoryStorage())
        await library.load()
        func add(_ title: String, _ project: NativeChatProjectReference? = nil) async throws -> UUID {
            let thread = try await library.createThread(project: project)
            _ = try await library.rename(threadID: thread.id, expectedRevision: thread.revision, title: title)
            return thread.id
        }
        for (name, chats) in [("Field notes", ["Soil samples", "Rain gauge"]), ("Harbor map", ["Tide table"]),
                              ("Paper lantern", ["Folding guide", "Wire frame"])] {
            let project = try XCTUnwrap(NativeChatProjectReference.forFolder(
                URL(fileURLWithPath: "/private/tmp/fusion-sidebar-fixture/\(name)"), displayName: name))
            projects.insert(project.key, at: 0)
            for chat in chats { _ = try await add(chat, project) }
        }
        for title in ["Loose three", "Loose two", "Loose one"] { loose.insert(try await add(title), at: 0) }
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

    private func frame(_ key: String) throws -> CGRect { try XCTUnwrap(frames.values[key], "No row for \(key)") }

    private func send(_ type: NSEvent.EventType, _ point: CGPoint) throws {
        let location = NSPoint(x: point.x, y: host.bounds.height - point.y)
        window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)))
    }

    func click(_ key: String) async throws {
        let frame = try frame(key), point = CGPoint(x: frame.minX + 12, y: frame.midY)
        try send(.leftMouseDown, point)
        try send(.leftMouseUp, point)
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
