import AppKit
import Foundation
import Network
import XCTest
@testable import FusionCore
@testable import FusionMac

@MainActor
final class NativeBrowserAgentTabsTests: XCTestCase {

    // MARK: - Loopback HTTP page server

    private final class LoopbackTabsServer: @unchecked Sendable {
        let listener: NWListener
        private(set) var port: UInt16 = 0
        private let queue = DispatchQueue(label: "test.browser.tabs.loopback")
        private let lock = NSLock()
        private var connections: [NWConnection] = []

        init() throws {
            let params = NWParameters.tcp
            let created = try NWListener(using: params, on: .any)
            listener = created
            let sem = DispatchSemaphore(value: 0)
            var boundPort: UInt16 = 0
            created.stateUpdateHandler = { state in
                if case .ready = state, let p = created.port?.rawValue {
                    boundPort = p
                    sem.signal()
                }
            }
            created.newConnectionHandler = { [weak self] conn in
                self?.handle(conn)
            }
            created.start(queue: queue)
            _ = sem.wait(timeout: .now() + 5)
            guard boundPort > 0 else { throw NSError(domain: "LoopbackTabsServer", code: 1) }
            port = boundPort
        }

        private func handle(_ conn: NWConnection) {
            lock.withLock { connections.append(conn) }
            conn.start(queue: queue)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
                let req = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let firstLine = req.split(separator: "\r\n").first.map(String.init) ?? ""
                let parts = firstLine.split(separator: " ")
                let path = parts.count >= 2 ? String(parts[1]) : "/"
                let (title, heading, body): (String, String, String)
                switch path {
                case "/alpha": (title, heading, body) = ("Alpha Page", "Alpha Heading", "Alpha Price 10")
                case "/beta": (title, heading, body) = ("Beta Page", "Beta Heading", "Beta Price 20")
                case "/gamma": (title, heading, body) = ("Gamma Page", "Gamma Heading", "Gamma Content")
                case "/delta": (title, heading, body) = ("Delta Page", "Delta Heading", "Delta Content")
                case "/epsilon": (title, heading, body) = ("Epsilon Page", "Epsilon Heading", "Epsilon Content")
                default: (title, heading, body) = ("Home Page", "Home Heading", "Home Body")
                }
                let html = "<!doctype html><html><head><title>\(title)</title></head><body><main><h1>\(heading)</h1><p>\(body)</p></main></body></html>"
                let response = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n\(html)"
                conn.send(content: Data(response.utf8), completion: .contentProcessed { _ in conn.cancel() })
            }
        }

        func url(_ path: String) -> String { "http://127.0.0.1:\(port)\(path)" }

        func stop() {
            listener.cancel()
            lock.withLock {
                for c in connections { c.cancel() }
                connections.removeAll()
            }
        }
    }

    // MARK: - Helpers

    private func eventually(timeout: Duration = .seconds(5), _ condition: @escaping @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !condition() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(condition(), "Condition did not become true within timeout")
    }

    private func makeWorkspace() async throws -> (WorkspaceStore, BrowserTabsTestRuntime, UUID, NativeChatPaneStore, NativeChatLibraryService, URL) {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("browser-tabs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let runtime = BrowserTabsTestRuntime()
        let owner = LocalProfileID()
        let library = NativeChatLibraryService(ownerID: owner, profile: BrowserTabsTestProfile(owner),
                                               storage: NativeChatThreadMemoryStorage())
        await library.load()
        let thread = try await library.createThread()
        let workspace = WorkspaceStore(makeChatRuntime: { runtime })
        workspace.bindChatLibrary(library)
        workspace.selectChat(threadID: thread.id)
        workspace.setWorkPanelCompactMode(false)
        let chatID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .chat })?.id)
        let pane = try XCTUnwrap(workspace.chatStore(for: chatID))
        return (workspace, runtime, chatID, pane, library, tempDir)
    }

    private func attachVisibleWindow(for session: LocalPreviewSession) -> NSWindow {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 620, height: 420),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSView(frame: CGRect(x: 0, y: 0, width: 620, height: 420))
        window.contentView = host
        session.webView.frame = host.bounds
        host.addSubview(session.webView)
        window.orderFront(nil)
        return window
    }

    private func show(_ session: LocalPreviewSession, in window: NSWindow) {
        guard let host = window.contentView else { return }
        if session.webView.superview !== host {
            session.webView.frame = host.bounds
            host.addSubview(session.webView)
        }
        for sub in host.subviews { sub.isHidden = (sub !== session.webView) }
    }

    private func decodeArguments(_ json: String) throws -> NativeBrowserToolArguments {
        try JSONDecoder().decode(NativeBrowserToolArguments.self, from: Data(json.utf8))
    }

    private func jsonObject(_ output: String) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
    }

    private func openArgs(url: String, newTab: Bool? = nil) throws -> NativeBrowserToolArguments {
        if let newTab {
            let data = try JSONSerialization.data(withJSONObject: ["url": url, "newTab": newTab])
            return try JSONDecoder().decode(NativeBrowserToolArguments.self, from: data)
        }
        return NativeBrowserToolArguments(url: url)
    }

    private func loadReady(_ session: LocalPreviewSession, expectedURL: String, html: String) async throws {
        let fastDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !session.canAllowBrowserAgent && session.navigationIssue == nil && ContinuousClock.now < fastDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        if !session.canAllowBrowserAgent {
            session.webView.loadHTMLString(html, baseURL: try XCTUnwrap(URL(string: expectedURL)))
            let deadline = ContinuousClock.now.advanced(by: .seconds(6))
            while !session.canAllowBrowserAgent && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertTrue(
                session.canAllowBrowserAgent,
                "Not ready: loading=\(session.webView.isLoading) url=\(String(describing: session.webView.url)) doc=\(String(describing: session.browserAuthority.documentID)) issue=\(String(describing: session.navigationIssue)) visible=\(session.isBrowserAgentVisible()) tornDown=\(session.isTornDown) consent=\(session.agentNavigationConsent != nil) addr=\(session.addressInput)"
            )
        }
    }

    // MARK: - 1. Asked for a new tab + 2. Compare two pages and switch back

    func testAskedForNewTabAndCompareTwoPagesThenSwitchBack() async throws {
        let server = try LoopbackTabsServer()
        defer { server.stop() }
        let (workspace, runtime, _, pane, _, tempDir) = try await makeWorkspace()
        defer {
            _ = workspace.finishNativeClose()
            try? FileManager.default.removeItem(at: tempDir)
        }

        let alpha = server.url("/alpha")
        let beta = server.url("/beta")
        pane.draft = "Compare \(alpha) and \(beta) in a new tab"
        XCTAssertTrue(pane.send())
        let req = try await runtime.nextRequest()
        let binding = try XCTUnwrap(req.browserBinding)
        await runtime.emit(.accepted, requestID: req.requestID)
        XCTAssertTrue(binding.configuration.tools.contains("browser_tabs"), "Tab-scoped chat must grant browser_tabs")

        // Open Page A
        let openA = try await binding.execute(.init(
            callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId,
            toolName: "browser_open",
            arguments: try openArgs(url: alpha)
        ))
        XCTAssertTrue(openA.success, openA.output)
        let tabA = try XCTUnwrap((try jsonObject(openA.output))["tabId"] as? String)
        let tabAUUID = try XCTUnwrap(UUID(uuidString: tabA))
        let sessionA = try XCTUnwrap(workspace.browsers.session(for: tabAUUID))
        let winA = attachVisibleWindow(for: sessionA)
        defer { winA.orderOut(nil) }
        try await loadReady(sessionA, expectedURL: alpha, html: "<html><head><title>Alpha Page</title></head><body><h1>Alpha Heading</h1></body></html>")

        let snapA = try await binding.execute(.init(
            callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId,
            toolName: "browser_snapshot",
            arguments: .init()
        ))
        XCTAssertTrue(snapA.success, snapA.output)
        XCTAssertTrue(snapA.output.contains("Alpha Heading"))

        // Open Page B in a NEW tab (no second user approval required)
        let openB = try await binding.execute(.init(
            callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId,
            toolName: "browser_open",
            arguments: try openArgs(url: beta, newTab: true)
        ))
        XCTAssertTrue(openB.success, openB.output)
        let tabB = try XCTUnwrap((try jsonObject(openB.output))["tabId"] as? String)
        XCTAssertNotEqual(tabA, tabB)
        let tabBUUID = try XCTUnwrap(UUID(uuidString: tabB))
        XCTAssertEqual(workspace.layout.panes.filter { $0.kind == .browser }.count, 2)
        XCTAssertEqual(workspace.layout.workPanel.selectedTabID, tabBUUID, "Person must see active tab change to Tab B")
        let sessionB = try XCTUnwrap(workspace.browsers.session(for: tabBUUID))
        show(sessionB, in: winA)
        try await loadReady(sessionB, expectedURL: beta, html: "<html><head><title>Beta Page</title></head><body><h1>Beta Heading</h1></body></html>")

        let snapB = try await binding.execute(.init(
            callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId,
            toolName: "browser_snapshot",
            arguments: .init()
        ))
        XCTAssertTrue(snapB.success, snapB.output)
        let docB = try XCTUnwrap((try jsonObject(snapB.output))["documentId"] as? String)
        XCTAssertTrue(snapB.output.contains("Beta Heading"))

        // List tabs -> sees both A and B
        let listed = try await binding.execute(.init(
            callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId,
            toolName: "browser_tabs",
            arguments: .init(action: "list")
        ))
        XCTAssertTrue(listed.success, listed.output)
        let tabs = try XCTUnwrap((try jsonObject(listed.output))["tabs"] as? [[String: Any]])
        XCTAssertEqual(tabs.count, 2)

        // Switch back to Tab A
        let selected = try await binding.execute(.init(
            callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId,
            toolName: "browser_tabs",
            arguments: .init(action: "select", tabId: tabA)
        ))
        XCTAssertTrue(selected.success, selected.output)
        let selectObj = try jsonObject(selected.output)
        XCTAssertEqual(selectObj["tabId"] as? String, tabA, "Receipt must name the now-active tab")
        XCTAssertEqual(workspace.layout.workPanel.selectedTabID, tabAUUID, "Person must see active tab switch back to Tab A")

        // Old documentId from Tab B must be invalid after switch
        let staleUse = try await binding.execute(.init(
            callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId,
            toolName: "browser_reload",
            arguments: .init(documentId: docB)
        ))
        XCTAssertFalse(staleUse.success, "Old references from Tab B must fail after switching to Tab A")

        show(sessionA, in: winA)
        // Fresh snapshot on Tab A reads Alpha
        let snapA2 = try await binding.execute(.init(
            callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId,
            toolName: "browser_snapshot",
            arguments: .init()
        ))
        XCTAssertTrue(snapA2.success, snapA2.output)
        XCTAssertTrue(snapA2.output.contains("Alpha Heading"))

        await runtime.emit(.completed(text: "Done", finishReason: "stop", usage: nil), requestID: req.requestID)
        try await eventually { !pane.isRunning }
    }

    // MARK: - 3. Similar page stays in one tab

    func testSimilarPageStaysInSameTab() async throws {
        let server = try LoopbackTabsServer()
        defer { server.stop() }
        let (workspace, runtime, _, pane, _, tempDir) = try await makeWorkspace()
        defer {
            _ = workspace.finishNativeClose()
            try? FileManager.default.removeItem(at: tempDir)
        }

        let alpha = server.url("/alpha")
        let beta = server.url("/beta")
        pane.draft = "Open \(alpha) then check \(beta)"
        XCTAssertTrue(pane.send())
        let req = try await runtime.nextRequest()
        let binding = try XCTUnwrap(req.browserBinding)
        await runtime.emit(.accepted, requestID: req.requestID)

        let open1 = try await binding.execute(.init(
            callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId,
            toolName: "browser_open",
            arguments: try openArgs(url: alpha)
        ))
        XCTAssertTrue(open1.success, open1.output)
        let tab1 = try XCTUnwrap((try jsonObject(open1.output))["tabId"] as? String)

        let open2 = try await binding.execute(.init(
            callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId,
            toolName: "browser_open",
            arguments: try openArgs(url: beta)
        ))
        XCTAssertTrue(open2.success, open2.output)
        let tab2 = try XCTUnwrap((try jsonObject(open2.output))["tabId"] as? String)
        XCTAssertEqual(tab1, tab2, "Without newTab, browser_open must reuse the same tab")
        XCTAssertEqual(workspace.layout.panes.filter { $0.kind == .browser }.count, 1)

        await runtime.emit(.completed(text: "Done", finishReason: "stop", usage: nil), requestID: req.requestID)
        try await eventually { !pane.isRunning }
    }

    // MARK: - 4. Foreign tab refused (person's tab & another chat's tab)

    func testForeignTabsNeverListedSelectedOrClosed() async throws {
        let server = try LoopbackTabsServer()
        defer { server.stop() }
        let (workspace, runtime, _, pane, _, tempDir) = try await makeWorkspace()
        defer {
            _ = workspace.finishNativeClose()
            try? FileManager.default.removeItem(at: tempDir)
        }

        // Add a user-owned browser tab with a private title
        workspace.add(.browser)
        let userTabID = try XCTUnwrap(workspace.layout.panes.last(where: { $0.kind == .browser })?.id)
        let userSession = try XCTUnwrap(workspace.browsers.session(for: userTabID))
        userSession.webView.loadHTMLString("<html><head><title>My Private Bank</title></head><body>Secret</body></html>",
                                           baseURL: URL(string: server.url("/alpha")))

        // Add another chat's agent tab
        workspace.add(.browser)
        let otherChatTabID = try XCTUnwrap(workspace.layout.panes.last(where: { $0.kind == .browser && $0.id != userTabID })?.id)
        workspace.browsers.associate(otherChatTabID, with: .init(paneID: UUID(), threadID: UUID(), selection: 99), privateTab: true)
        let otherSession = try XCTUnwrap(workspace.browsers.session(for: otherChatTabID))
        otherSession.webView.loadHTMLString("<html><head><title>Other Chat Secret</title></head><body>Other</body></html>",
                                            baseURL: URL(string: server.url("/beta")))

        let alpha = server.url("/alpha")
        pane.draft = "Open \(alpha) in the browser"
        XCTAssertTrue(pane.send())
        let req = try await runtime.nextRequest()
        let binding = try XCTUnwrap(req.browserBinding)
        await runtime.emit(.accepted, requestID: req.requestID)

        let openOwn = try await binding.execute(.init(
            callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId,
            toolName: "browser_open",
            arguments: try openArgs(url: alpha, newTab: true)
        ))
        XCTAssertTrue(openOwn.success, openOwn.output)

        let listed = try await binding.execute(.init(
            callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId,
            toolName: "browser_tabs",
            arguments: .init(action: "list")
        ))
        XCTAssertTrue(listed.success, listed.output)
        XCTAssertFalse(listed.output.contains("My Private Bank"), "User tab title must never reach model")
        XCTAssertFalse(listed.output.contains("Other Chat Secret"), "Other chat tab title must never reach model")
        XCTAssertFalse(listed.output.contains(userTabID.uuidString.lowercased()))
        XCTAssertFalse(listed.output.contains(otherChatTabID.uuidString.lowercased()))

        for foreign in [userTabID, otherChatTabID] {
            let sel = try await binding.execute(.init(
                callID: UUID().uuidString.lowercased(),
                grantID: binding.configuration.grantId,
                toolName: "browser_tabs",
                arguments: .init(action: "select", tabId: foreign.uuidString.lowercased())
            ))
            XCTAssertFalse(sel.success, "Selecting foreign tab must be refused")

            let cls = try await binding.execute(.init(
                callID: UUID().uuidString.lowercased(),
                grantID: binding.configuration.grantId,
                toolName: "browser_tabs",
                arguments: .init(action: "close", tabId: foreign.uuidString.lowercased())
            ))
            XCTAssertFalse(cls.success, "Closing foreign tab must be refused")
            XCTAssertNotNil(workspace.browsers.session(for: foreign), "Foreign tab must remain open")
        }

        await runtime.emit(.completed(text: "Done", finishReason: "stop", usage: nil), requestID: req.requestID)
        try await eventually { !pane.isRunning }
    }

    // MARK: - 5. Limit: 4 agent tabs per chat, nothing closed automatically

    func testM64FourAgentTabsAlongsideFourPersonalWorkTabs() async throws {
        try await exerciseM64FullPanel(checkNarrowTabBar: false)
    }

    func testM64NarrowNativeTabBarWithEightWorkTabs() async throws {
        try await exerciseM64FullPanel(checkNarrowTabBar: true)
    }

    private func exerciseM64FullPanel(checkNarrowTabBar: Bool) async throws {
        let server = try LoopbackTabsServer()
        defer { server.stop() }
        let (workspace, runtime, chatID, pane, _, tempDir) = try await makeWorkspace()
        defer {
            _ = workspace.finishNativeClose()
            try? FileManager.default.removeItem(at: tempDir)
        }
        for kind: PaneKind in [.code, .browser, .terminal, .browser] { workspace.add(kind) }
        let personal = workspace.layout.panes
        XCTAssertEqual(personal.count, 5)
        let oldBrowserIDs = personal.filter { $0.kind == .browser }.map(\.id)
        let oldBrowsers = try oldBrowserIDs.map { try XCTUnwrap(workspace.browsers.session(for: $0)) }
        oldBrowsers[0].addressInput = server.url("/personal-a")
        oldBrowsers[1].addressInput = server.url("/personal-b")

        let urls = ["/alpha", "/beta", "/gamma", "/delta", "/epsilon"].map { server.url($0) }
        workspace.focus(chatID)
        pane.draft = "Open \(urls.joined(separator: " ")) in the browser"
        XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()
        let binding = try XCTUnwrap(request.browserBinding)
        await runtime.emit(.accepted, requestID: request.requestID)
        func use(_ tool: String, _ arguments: NativeBrowserToolArguments) async throws -> NativeBrowserToolResult {
            try await binding.execute(.init(callID: UUID().uuidString.lowercased(),
                grantID: binding.configuration.grantId, toolName: tool, arguments: arguments))
        }
        func openedID(_ result: NativeBrowserToolResult) throws -> String {
            XCTAssertTrue(result.success, result.output)
            return try XCTUnwrap(jsonObject(result.output)["tabId"] as? String)
        }

        let first = try openedID(await use("browser_open", .init(url: urls[0])))
        let same = try openedID(await use("browser_open", .init(url: urls[0])))
        XCTAssertEqual(first, same)
        var ids = [first]
        for url in urls[1..<4] {
            try ids.append(openedID(await use("browser_tabs", .init(url: url, action: "new"))))
        }
        XCTAssertEqual(Set(ids).count, 4)
        XCTAssertEqual(workspace.layout.workTabs.count, 8)
        XCTAssertFalse(workspace.canAddPane)
        if checkNarrowTabBar { try await assertM64NarrowTabBar(workspace) }
        let refused = try await use("browser_tabs", .init(url: urls[4], action: "new"))
        XCTAssertFalse(refused.success)
        XCTAssertEqual(refused.output, "Four agent tabs are open. Close one of your tabs or navigate in one.")

        let selection = try await use("browser_tabs", .init(action: "select", tabId: first))
        XCTAssertTrue(selection.success, selection.output)
        let listed = try await use("browser_tabs", .init(action: "list"))
        let tabs = try XCTUnwrap(jsonObject(listed.output)["tabs"] as? [[String: Any]])
        XCTAssertEqual(tabs.filter { $0["current"] as? Bool == true }.first?["tabId"] as? String, first)
        XCTAssertEqual(Set(tabs.compactMap { $0["tabId"] as? String }), Set(ids))
        let closed = try await use("browser_tabs", .init(action: "close", tabId: first))
        XCTAssertTrue(closed.success, closed.output)
        XCTAssertEqual(workspace.layout.panes.filter { personal.contains($0) }, personal)
        XCTAssertTrue(workspace.browsers.session(for: oldBrowserIDs[0]) === oldBrowsers[0])
        XCTAssertTrue(workspace.browsers.session(for: oldBrowserIDs[1]) === oldBrowsers[1])
        XCTAssertEqual(oldBrowsers.map(\.addressInput), [server.url("/personal-a"), server.url("/personal-b")])

        await runtime.emit(.completed(text: "Done", finishReason: "stop", usage: nil), requestID: request.requestID)
        try await eventually { !pane.isRunning }
    }

    private func assertM64NarrowTabBar(_ workspace: WorkspaceStore) async throws {
        let bar = NativeWorkPanelTabBar(workspace: workspace)
        let width: CGFloat = 280 // NativePaneScrollView minimum for the browser panel.
        bar.frame = NSRect(x: 0, y: 0, width: width, height: NativeWorkPanelTabBar.chromeHeight)
        XCTAssertNil(bar.window)
        try await eventually {
            bar.layoutSubtreeIfNeeded()
            return bar.overflowButtonFrame != nil
        }
        let panes = workspace.layout.workTabs
        let visible = panes.filter { bar.tabFrame(for: $0.id) != nil }.map(\.id)
        XCTAssertEqual(Set(visible + bar.hiddenTabIDs), Set(panes.map(\.id)))
        XCTAssertEqual(visible.count + bar.hiddenTabIDs.count, 8)
        let selected = try XCTUnwrap(workspace.layout.workPanel.selectedTabID)
        XCTAssertNotNil(bar.tabFrame(for: selected))
        let frame = try XCTUnwrap(bar.overflowButtonFrame)
        let more = try XCTUnwrap(bar.hitTest(NSPoint(x: frame.midX, y: frame.midY)) as? NSButton)
        XCTAssertTrue(more.isEnabled)
        XCTAssertEqual(more.accessibilityIdentifier(), "workspace.workPanelOverflow")
    }

    func testFourTabLimitRefusesFifthWithoutClosingAnyTab() async throws {
        let server = try LoopbackTabsServer()
        defer { server.stop() }
        let (workspace, runtime, _, pane, _, tempDir) = try await makeWorkspace()
        defer {
            _ = workspace.finishNativeClose()
            try? FileManager.default.removeItem(at: tempDir)
        }

        let urls = ["/alpha", "/beta", "/gamma", "/delta", "/epsilon"].map { server.url($0) }
        pane.draft = "Open \(urls.joined(separator: " ")) in separate tabs"
        XCTAssertTrue(pane.send())
        let req = try await runtime.nextRequest()
        let binding = try XCTUnwrap(req.browserBinding)
        await runtime.emit(.accepted, requestID: req.requestID)

        var openedIDs: [String] = []
        for (i, u) in urls.prefix(4).enumerated() {
            let r = try await binding.execute(.init(
                callID: UUID().uuidString.lowercased(),
                grantID: binding.configuration.grantId,
                toolName: "browser_open",
                arguments: try openArgs(url: u, newTab: i > 0 ? true : nil)
            ))
            XCTAssertTrue(r.success, "Tab \(i + 1) failed: \(r.output)")
            openedIDs.append(try XCTUnwrap((try jsonObject(r.output))["tabId"] as? String))
        }
        XCTAssertEqual(Set(openedIDs).count, 4)

        let fifth = try await binding.execute(.init(
            callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId,
            toolName: "browser_open",
            arguments: try openArgs(url: urls[4], newTab: true)
        ))
        XCTAssertFalse(fifth.success, "5th tab must fail at the 4-tab limit")
        XCTAssertEqual(fifth.output, "Four agent tabs are open. Close one of your tabs or navigate in one.")
        XCTAssertEqual(workspace.layout.panes.filter { $0.kind == .browser }.count, 4, "Nothing may be closed automatically")

        await runtime.emit(.completed(text: "Done", finishReason: "stop", usage: nil), requestID: req.requestID)
        try await eventually { !pane.isRunning }
    }

    // MARK: - 6. Closed tab by person is gone with clear answer

    func testTabClosedByPersonReturnsClearAnswer() async throws {
        let server = try LoopbackTabsServer()
        defer { server.stop() }
        let (workspace, runtime, _, pane, _, tempDir) = try await makeWorkspace()
        defer {
            _ = workspace.finishNativeClose()
            try? FileManager.default.removeItem(at: tempDir)
        }

        let alpha = server.url("/alpha")
        let beta = server.url("/beta")
        pane.draft = "Open \(alpha) and \(beta) in two tabs"
        XCTAssertTrue(pane.send())
        let req = try await runtime.nextRequest()
        let binding = try XCTUnwrap(req.browserBinding)
        await runtime.emit(.accepted, requestID: req.requestID)

        let rA = try await binding.execute(.init(
            callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId,
            toolName: "browser_open",
            arguments: try openArgs(url: alpha)
        ))
        XCTAssertTrue(rA.success, rA.output)
        let rB = try await binding.execute(.init(
            callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId,
            toolName: "browser_open",
            arguments: try openArgs(url: beta, newTab: true)
        ))
        XCTAssertTrue(rB.success, rB.output)
        let tabB = try XCTUnwrap((try jsonObject(rB.output))["tabId"] as? String)
        let tabBUUID = try XCTUnwrap(UUID(uuidString: tabB))

        // Person closes Tab B
        workspace.requestClose(tabBUUID)
        XCTAssertNil(workspace.browsers.session(for: tabBUUID))

        let selClosed = try await binding.execute(.init(
            callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId,
            toolName: "browser_tabs",
            arguments: .init(action: "select", tabId: tabB)
        ))
        XCTAssertFalse(selClosed.success)
        XCTAssertTrue(selClosed.output.lowercased().contains("closed"), selClosed.output)

        await runtime.emit(.completed(text: "Done", finishReason: "stop", usage: nil), requestID: req.requestID)
        try await eventually { !pane.isRunning }
    }

    // MARK: - 7. Stop during a switch

    func testStopDuringTabSwitchCancelsCleanly() async throws {
        let server = try LoopbackTabsServer()
        defer { server.stop() }
        let (workspace, runtime, _, pane, _, tempDir) = try await makeWorkspace()
        defer {
            _ = workspace.finishNativeClose()
            try? FileManager.default.removeItem(at: tempDir)
        }

        let alpha = server.url("/alpha")
        let beta = server.url("/beta")
        pane.draft = "Open \(alpha) and \(beta)"
        XCTAssertTrue(pane.send())
        let req = try await runtime.nextRequest()
        let binding = try XCTUnwrap(req.browserBinding)
        await runtime.emit(.accepted, requestID: req.requestID)

        let rA = try await binding.execute(.init(
            callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId,
            toolName: "browser_open",
            arguments: try openArgs(url: alpha)
        ))
        XCTAssertTrue(rA.success, rA.output)
        let tabA = try XCTUnwrap((try jsonObject(rA.output))["tabId"] as? String)

        let rB = try await binding.execute(.init(
            callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId,
            toolName: "browser_open",
            arguments: try openArgs(url: beta, newTab: true)
        ))
        XCTAssertTrue(rB.success, rB.output)

        // Stop cancels binding right before/during switch
        binding.cancel()
        do {
            _ = try await binding.execute(.init(
                callID: UUID().uuidString.lowercased(),
                grantID: binding.configuration.grantId,
                toolName: "browser_tabs",
                arguments: .init(action: "select", tabId: tabA)
            ))
            XCTFail("Expected cancelled error when Stop fires during switch")
        } catch {
            XCTAssertEqual(error as? NativeRuntimeError, .cancelled)
        }

        await runtime.emit(.completed(text: "Stopped", finishReason: "stop", usage: nil), requestID: req.requestID)
        try await eventually { !pane.isRunning }
    }

    // MARK: - 8. Second message in the same chat still uses its tabs

    func testSecondMessageInSameChatStillSwitchesAndClosesOwnTabs() async throws {
        let server = try LoopbackTabsServer()
        defer { server.stop() }
        let (workspace, runtime, _, pane, _, tempDir) = try await makeWorkspace()
        defer {
            _ = workspace.finishNativeClose()
            try? FileManager.default.removeItem(at: tempDir)
        }

        let alpha = server.url("/alpha")
        let beta = server.url("/beta")

        // Message 1: open Tab A and Tab B
        pane.draft = "Open \(alpha) and \(beta) in two tabs"
        XCTAssertTrue(pane.send())
        let req1 = try await runtime.nextRequest()
        let binding1 = try XCTUnwrap(req1.browserBinding)
        await runtime.emit(.accepted, requestID: req1.requestID)

        let rA = try await binding1.execute(.init(
            callID: UUID().uuidString.lowercased(),
            grantID: binding1.configuration.grantId,
            toolName: "browser_open",
            arguments: try openArgs(url: alpha)
        ))
        XCTAssertTrue(rA.success, rA.output)
        let tabA = try XCTUnwrap((try jsonObject(rA.output))["tabId"] as? String)
        let tabAUUID = try XCTUnwrap(UUID(uuidString: tabA))
        let sessionA = try XCTUnwrap(workspace.browsers.session(for: tabAUUID))
        let winA = attachVisibleWindow(for: sessionA)
        defer { winA.orderOut(nil) }
        try await loadReady(sessionA, expectedURL: alpha, html: "<html><head><title>Alpha Page</title></head><body><h1>Alpha Heading</h1></body></html>")

        let rB = try await binding1.execute(.init(
            callID: UUID().uuidString.lowercased(),
            grantID: binding1.configuration.grantId,
            toolName: "browser_open",
            arguments: try openArgs(url: beta, newTab: true)
        ))
        XCTAssertTrue(rB.success, rB.output)
        let tabB = try XCTUnwrap((try jsonObject(rB.output))["tabId"] as? String)
        let tabBUUID = try XCTUnwrap(UUID(uuidString: tabB))
        let sessionB = try XCTUnwrap(workspace.browsers.session(for: tabBUUID))
        show(sessionB, in: winA)
        try await loadReady(sessionB, expectedURL: beta, html: "<html><head><title>Beta Page</title></head><body><h1>Beta Heading</h1></body></html>")

        await runtime.emit(.completed(text: "Opened both", finishReason: "stop", usage: nil), requestID: req1.requestID)
        try await eventually { !pane.isRunning }

        // Message 2: list, switch back to Tab A, read Alpha, close Tab B
        pane.draft = "Switch back to \(alpha) and close Beta"
        XCTAssertTrue(pane.send())
        let req2 = try await runtime.nextRequest(after: req1.requestID)
        let binding2 = try XCTUnwrap(req2.browserBinding)
        await runtime.emit(.accepted, requestID: req2.requestID)

        let list2 = try await binding2.execute(.init(
            callID: UUID().uuidString.lowercased(),
            grantID: binding2.configuration.grantId,
            toolName: "browser_tabs",
            arguments: .init(action: "list")
        ))
        XCTAssertTrue(list2.success, list2.output)
        let tabs2 = try XCTUnwrap((try jsonObject(list2.output))["tabs"] as? [[String: Any]])
        XCTAssertEqual(tabs2.count, 2, "Both tabs from Message 1 must still be visible in Message 2")

        let sel2 = try await binding2.execute(.init(
            callID: UUID().uuidString.lowercased(),
            grantID: binding2.configuration.grantId,
            toolName: "browser_tabs",
            arguments: .init(action: "select", tabId: tabA)
        ))
        XCTAssertTrue(sel2.success, sel2.output)

        show(sessionA, in: winA)
        let snap2 = try await binding2.execute(.init(
            callID: UUID().uuidString.lowercased(),
            grantID: binding2.configuration.grantId,
            toolName: "browser_snapshot",
            arguments: .init()
        ))
        XCTAssertTrue(snap2.success, snap2.output)
        XCTAssertTrue(snap2.output.contains("Alpha Heading"))

        let close2 = try await binding2.execute(.init(
            callID: UUID().uuidString.lowercased(),
            grantID: binding2.configuration.grantId,
            toolName: "browser_tabs",
            arguments: .init(action: "close", tabId: tabB)
        ))
        XCTAssertTrue(close2.success, close2.output)
        XCTAssertNil(workspace.browsers.session(for: tabBUUID))

        await runtime.emit(.completed(text: "Switched and closed", finishReason: "stop", usage: nil), requestID: req2.requestID)
        try await eventually { !pane.isRunning }
    }
}

private actor BrowserTabsTestRuntime: LegacyPreparedTestRuntime {
    private var requests: [NativeRuntimeGenerateRequest] = []
    private var streams: [String: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation] = [:]

    nonisolated func supportsBrowserOpening(for provider: NativeLocalProviderKind) -> Bool { true }

    nonisolated func events(for request: NativeRuntimeGenerateRequest,
                            toolHandler: NativeWorkspaceToolHandler?) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        events(for: request)
    }

    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in
            Task { await self.register(request, continuation: continuation) }
        }
    }

    func cancel(requestID: String) async {
        streams.removeValue(forKey: requestID)?.finish(throwing: NativeRuntimeError.cancelled)
    }

    func emit(_ event: NativeRuntimeEvent, requestID: String) {
        streams[requestID]?.yield(event)
        if case .completed = event { streams.removeValue(forKey: requestID)?.finish() }
    }

    func nextRequest(after requestID: String? = nil) async throws -> NativeRuntimeGenerateRequest {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while true {
            if let req = requests.first(where: { requestID == nil || $0.requestID != requestID }) { return req }
            guard ContinuousClock.now < deadline else { throw NSError(domain: "BrowserTabsTestRuntime", code: 1) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func register(_ request: NativeRuntimeGenerateRequest,
                          continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation) {
        requests.append(request)
        streams[request.requestID] = continuation
    }
}

private actor BrowserTabsTestProfile: NativeDeviceProfileProviding {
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
