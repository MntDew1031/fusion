import AppKit
import Darwin
import FusionCore
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor
final class BrowserFindTests: XCTestCase {
    private var previousActivationPolicy: NSApplication.ActivationPolicy?

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        previousActivationPolicy = NSApp.activationPolicy()
    }

    override func tearDown() {
        if let previousActivationPolicy, previousActivationPolicy != NSApp.activationPolicy() {
            _ = NSApp.setActivationPolicy(previousActivationPolicy)
        }
        previousActivationPolicy = nil
        super.tearDown()
    }

    func testFindDisabledWhenActivePaneIsCode() async {
        let workspace = WorkspaceStore()
        defer { _ = workspace.finishNativeClose() }

        workspace.add(.code)
        let codePane = workspace.layout.panes.first { $0.kind == .code }!
        workspace.focus(codePane.id)

        XCTAssertFalse(workspace.canFindActiveBrowser)
        XCTAssertFalse(workspace.findActiveBrowser())
        XCTAssertNil(workspace.browserFindFocusRequest)
    }

    func testFindDisabledWhenBrowserHasNoLoadedURL() async throws {
        let workspace = WorkspaceStore()
        defer { _ = workspace.finishNativeClose() }

        workspace.add(.browser)
        let browserID = workspace.layout.focusedPaneID
        let session = try XCTUnwrap(workspace.browsers.session(for: browserID))

        XCTAssertNil(session.currentURL)
        XCTAssertFalse(session.canShowFind)
        XCTAssertFalse(workspace.canFindActiveBrowser)
        XCTAssertFalse(workspace.findActiveBrowser())
        XCTAssertNil(workspace.browserFindFocusRequest)
        XCTAssertFalse(session.isFindPresented)
    }

    func testFindEnabledWhenBrowserHasURL() async throws {
        let workspace = WorkspaceStore()
        defer { _ = workspace.finishNativeClose() }

        workspace.add(.browser)
        let browserID = workspace.layout.focusedPaneID
        let session = try XCTUnwrap(workspace.browsers.session(for: browserID))
        session.currentURL = URL(string: "http://127.0.0.1:8080")

        XCTAssertTrue(session.canShowFind)
        XCTAssertTrue(workspace.canFindActiveBrowser)
        XCTAssertTrue(workspace.canFindFocusedDocument)

        let shown = workspace.findFocusedDocument()
        XCTAssertTrue(shown)
        XCTAssertTrue(session.isFindPresented)
        XCTAssertNotNil(workspace.browserFindFocusRequest)
        XCTAssertEqual(workspace.browserFindFocusRequest?.paneID, browserID)
    }

    func testFindClearsAddressFocusRequestAndAddressClearsFindFocusRequest() async throws {
        let workspace = WorkspaceStore()
        defer { _ = workspace.finishNativeClose() }

        workspace.add(.browser)
        let browserID = workspace.layout.focusedPaneID
        let session = try XCTUnwrap(workspace.browsers.session(for: browserID))
        session.currentURL = URL(string: "http://127.0.0.1:8080")

        // 1. Focus Address
        workspace.focusActiveBrowserAddress()
        XCTAssertNotNil(workspace.browserAddressFocusRequest)
        XCTAssertNil(workspace.browserFindFocusRequest)

        // 2. Open Find (Cmd-F)
        let shown = workspace.findActiveBrowser()
        XCTAssertTrue(shown)
        XCTAssertNil(workspace.browserAddressFocusRequest)
        XCTAssertNotNil(workspace.browserFindFocusRequest)
        XCTAssertEqual(workspace.browserFindFocusRequest?.paneID, browserID)

        // 3. Focus Address again (Cmd-L)
        workspace.focusActiveBrowserAddress()
        XCTAssertNotNil(workspace.browserAddressFocusRequest)
        XCTAssertNil(workspace.browserFindFocusRequest)
    }

    func testProjectForgetModalSynchronouslyRetiresFindRequest() async throws {
        let services = NativeProjectServices(profileID: LocalProfileID())
        let workspace = WorkspaceStore()
        workspace.projects = services.makeWindow()
        defer { _ = workspace.finishNativeClose() }

        workspace.add(.browser)
        let browserID = workspace.layout.focusedPaneID
        let session = try XCTUnwrap(workspace.browsers.session(for: browserID))
        session.currentURL = URL(string: "http://127.0.0.1:8080")

        _ = workspace.findActiveBrowser()
        XCTAssertNotNil(workspace.browserFindFocusRequest)

        let projectRecord = try ProjectGrantRecord(
            ownerID: LocalProfileID(), revision: 1, bookmark: Data([1]),
            displayName: "Saved Folder", createdAt: .distantFuture, updatedAt: .distantFuture
        )
        workspace.requestProjectForget(projectRecord)
        XCTAssertTrue(workspace.hasPendingConfirmation)
        XCTAssertNil(workspace.browserFindFocusRequest)
        XCTAssertFalse(workspace.canFindActiveBrowser)
        XCTAssertFalse(workspace.findActiveBrowser())
    }

    func testNativeWindowFreezeSynchronouslyRetiresFindRequest() async throws {
        let workspace = WorkspaceStore()
        defer { _ = workspace.finishNativeClose() }
        workspace.add(.browser)
        let paneID = workspace.layout.focusedPaneID
        let session = try XCTUnwrap(workspace.browsers.session(for: paneID))
        session.currentURL = URL(string: "http://127.0.0.1:8080")

        XCTAssertTrue(workspace.findActiveBrowser())
        XCTAssertNotNil(workspace.browserFindFocusRequest)
        XCTAssertTrue(workspace.requestNativeWindowClose(retry: {}))
        XCTAssertTrue(workspace.isInputFrozen)
        XCTAssertNil(workspace.browserFindFocusRequest)
        XCTAssertFalse(workspace.canFindActiveBrowser)
        XCTAssertFalse(workspace.findActiveBrowser())
    }

    func testPresentQuickOpenRetiresOutstandingFindRequestAndRefusesFind() async throws {
        let workspace = WorkspaceStore()
        workspace.requestPreset(.code)
        workspace.nativeCloseIsProtected = { true }
        workspace.nativeCompositionIsClear = { true }
        let codePaneID = workspace.layout.focusedPaneID
        let gates = RecoveryTestGates()
        let access = RecoveryAccessStub(gates: gates)
        let services = NativeProjectServices(
            profileID: access.profile,
            access: access,
            contentAccess: BrowserFindContentAccess(),
            fileContentReader: BrowserFindContentReader(),
            readerFactory: { _ in BrowserFindDirectoryReader() }
        )
        let projectWindow = services.makeWindow()
        workspace.projects = projectWindow
        await projectWindow.syncPanes([codePaneID])

        let request = try XCTUnwrap(projectWindow.chooseFolder())
        projectWindow.pickerCompleted(
            .success([URL(fileURLWithPath: "/synthetic/browser-find")]),
            request: request
        )
        projectWindow.confirmConsent()
        await projectWindow.waitForOpening()
        XCTAssertEqual(projectWindow.phase, .idle)
        let tree = try XCTUnwrap(projectWindow.trees[codePaneID])
        tree.openRoot()
        await tree.waitForPendingRequests()

        defer { _ = workspace.finishNativeClose() }
        workspace.add(.browser)
        let paneID = workspace.layout.focusedPaneID
        let session = try XCTUnwrap(workspace.browsers.session(for: paneID))
        session.currentURL = URL(string: "http://127.0.0.1:8080")

        XCTAssertTrue(workspace.findActiveBrowser())
        XCTAssertNotNil(workspace.browserFindFocusRequest)
        XCTAssertTrue(workspace.canPresentQuickOpen)
        workspace.presentQuickOpen()
        XCTAssertTrue(workspace.quickOpen.isPresented)
        XCTAssertFalse(workspace.canFindActiveBrowser)
        XCTAssertFalse(workspace.findActiveBrowser())
        XCTAssertNil(workspace.browserFindFocusRequest)
        XCTAssertFalse(session.isTornDown)
        workspace.quickOpen.dismiss()
        await projectWindow.close()
    }

    func testMultipleBrowserPanesHaveIndependentFindState() async throws {
        let workspace = WorkspaceStore()
        defer { _ = workspace.finishNativeClose() }

        workspace.add(.browser)
        let browser1ID = workspace.layout.focusedPaneID
        let session1 = try XCTUnwrap(workspace.browsers.session(for: browser1ID))
        session1.currentURL = URL(string: "http://127.0.0.1:8080/page1")

        workspace.add(.browser)
        let browser2ID = workspace.layout.focusedPaneID
        let session2 = try XCTUnwrap(workspace.browsers.session(for: browser2ID))
        session2.currentURL = URL(string: "http://127.0.0.1:8080/page2")

        XCTAssertNotEqual(browser1ID, browser2ID)

        // Focus browser 1
        workspace.focus(browser1ID)
        XCTAssertEqual(workspace.focusedBrowserPaneID, browser1ID)
        XCTAssertTrue(workspace.admitsBrowserInteraction(paneID: browser1ID, session: session1))
        XCTAssertFalse(workspace.admitsBrowserInteraction(paneID: browser2ID, session: session2))

        _ = workspace.findActiveBrowser()
        XCTAssertTrue(session1.isFindPresented)
        XCTAssertFalse(session2.isFindPresented)
        XCTAssertEqual(workspace.browserFindFocusRequest?.paneID, browser1ID)

        session1.updateFindQuery("searchA")
        XCTAssertEqual(session1.findQuery, "searchA")
        XCTAssertEqual(session2.findQuery, "")

        // Switch focus to browser 2
        workspace.focus(browser2ID)
        XCTAssertEqual(workspace.focusedBrowserPaneID, browser2ID)
        XCTAssertNil(workspace.browserFindFocusRequest)
        XCTAssertFalse(workspace.admitsBrowserInteraction(paneID: browser1ID, session: session1))
        XCTAssertTrue(workspace.admitsBrowserInteraction(paneID: browser2ID, session: session2))

        // Browser 1's find remains open in UI, but interaction is gated
        XCTAssertTrue(session1.isFindPresented)
        XCTAssertFalse(session2.isFindPresented)

        // Open find in browser 2
        _ = workspace.findActiveBrowser()
        XCTAssertTrue(session2.isFindPresented)
        XCTAssertEqual(workspace.browserFindFocusRequest?.paneID, browser2ID)
    }

    func testFindQueryAndMatchLifecycle() async throws {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        let backend = BrowserFindBackend(session: session)

        session.currentURL = URL(string: "http://127.0.0.1:8080")
        XCTAssertTrue(session.canShowFind)
        XCTAssertFalse(session.canFindNextOrPrevious)

        // Show find
        _ = session.showFind()
        XCTAssertTrue(session.isFindPresented)

        // Empty query
        session.updateFindQuery("   ")
        XCTAssertFalse(session.canFindNextOrPrevious)
        XCTAssertNil(session.findMatchFound)

        // Non-empty query
        session.updateFindQuery("keyword")
        XCTAssertEqual(session.findQuery, "keyword")
        XCTAssertTrue(session.canFindNextOrPrevious)
        XCTAssertEqual(backend.calls.map(\.query), ["", "keyword"])
        backend.completeCall(at: 1, matchFound: false)
        XCTAssertEqual(session.findMatchFound, false)
        XCTAssertFalse(session.canFindNextOrPrevious)

        // Hide find
        session.hideFind()
        XCTAssertFalse(session.isFindPresented)
        XCTAssertNil(session.findMatchFound)
    }

    func testTearDownResetsAllFindState() async throws {
        let session = LocalPreviewSession(paneID: UUID())
        let backend = BrowserFindBackend(session: session)
        session.currentURL = URL(string: "http://127.0.0.1:8080")
        _ = session.showFind()
        session.updateFindQuery("active")

        XCTAssertTrue(session.isFindPresented)
        XCTAssertEqual(session.findQuery, "active")

        session.tearDown()
        XCTAssertTrue(session.isTornDown)
        XCTAssertFalse(session.isFindPresented)
        XCTAssertEqual(session.findQuery, "")
        XCTAssertNil(session.findMatchFound)
        XCTAssertFalse(session.canShowFind)
        XCTAssertEqual(backend.calls.last?.query, "",
                       "Teardown must clear WebKit highlights before closing the session")
        backend.completeCall(at: 0, matchFound: true)
        XCTAssertNil(session.findMatchFound, "A torn-down session must reject an earlier completion")
    }

    func testLatestQueryCompletionWinsWhenResultsReturnOutOfOrder() throws {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        let backend = BrowserFindBackend(session: session)
        session.currentURL = URL(string: "http://127.0.0.1:8080")
        XCTAssertTrue(session.showFind())

        session.updateFindQuery("old")
        session.updateFindQuery("new")
        XCTAssertEqual(backend.calls.map(\.query), ["old", "new"])
        backend.completeCall(at: 1, matchFound: true)
        XCTAssertEqual(session.findMatchFound, true)
        backend.completeCall(at: 0, matchFound: false)
        XCTAssertEqual(session.findMatchFound, true, "The obsolete query must not overwrite the latest result")
    }

    func testHiddenFindRejectsLateCompletion() throws {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        let backend = BrowserFindBackend(session: session)
        session.currentURL = URL(string: "http://127.0.0.1:8080")
        XCTAssertTrue(session.showFind())
        session.updateFindQuery("needle")

        session.hideFind()
        XCTAssertFalse(session.isFindPresented)
        XCTAssertNil(session.findMatchFound)
        XCTAssertEqual(backend.calls.map(\.query), ["needle", ""])
        backend.completeCall(at: 0, matchFound: true)
        XCTAssertNil(session.findMatchFound, "A hidden find bar must reject an earlier completion")
    }

    func testNavigationInvalidatesPriorDocumentCompletion() throws {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        let backend = BrowserFindBackend(session: session)
        session.currentURL = URL(string: "http://127.0.0.1:8080/old")
        XCTAssertTrue(session.showFind())
        session.updateFindQuery("needle")

        session.navigate(to: "http://127.0.0.1:8080/new")
        XCTAssertNil(session.findMatchFound)
        backend.completeCall(at: 0, matchFound: true)
        XCTAssertNil(session.findMatchFound, "A prior document cannot publish into the new navigation epoch")
    }

    func testProvisionalFailureClearsPublishedMatchAndRejectsDeferredCompletion() throws {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        let backend = BrowserFindBackend(session: session)
        session.currentURL = URL(string: "http://127.0.0.1:1/failure")
        XCTAssertTrue(session.showFind())
        session.recordNavigationStart()

        session.updateFindQuery("published")
        backend.completeCall(at: 0, matchFound: true)
        XCTAssertEqual(session.findMatchFound, true)

        session.updateFindQuery("deferred")
        session.recordProvisionalFailure(
            NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost)
        )

        XCTAssertTrue(session.isFindPresented)
        XCTAssertEqual(session.findQuery, "deferred")
        XCTAssertNil(session.findMatchFound)
        XCTAssertEqual(backend.calls.map(\.query), ["published", "deferred", ""])
        backend.completeCall(at: 1, matchFound: true)
        XCTAssertNil(session.findMatchFound, "A completion from the failed navigation must stay retired")
    }

    func testRealProvisionalNavigationFailureResetsFindWhilePreservingBarAndQuery() async throws {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        let endpoint = try BrowserFindRefusingLoopbackEndpoint()
        defer { endpoint.close() }
        let failureURL = "http://127.0.0.1:\(endpoint.port)/fusion-browser-find-\(UUID().uuidString)"
        session.currentURL = try XCTUnwrap(URL(string: failureURL))
        XCTAssertTrue(session.showFind())

        // On Darwin a bound-but-not-listening socket silently drops connection
        // attempts. Release it to produce ECONNREFUSED. If another process wins
        // this short port reuse race, the exact failure assertion cannot pass.
        endpoint.close()
        session.navigate(to: failureURL)
        session.updateFindQuery("retained query")
        let failed = await waitUntil {
            session.navigationIssue?.contains("Could not connect to local server") == true && !session.isLoading
        }

        XCTAssertTrue(failed, "The loopback connection refusal must reach the real WKNavigationDelegate failure path; issue=\(String(describing: session.navigationIssue)), address=\(session.addressInput), loading=\(session.isLoading)")
        XCTAssertTrue(session.isFindPresented)
        XCTAssertEqual(session.findQuery, "retained query")
        XCTAssertNil(session.findMatchFound)
    }

    func testRepeatedCommandFRefocusesWithoutAdvancingMatch() throws {
        let workspace = WorkspaceStore()
        defer { _ = workspace.finishNativeClose() }
        workspace.add(.browser)
        let paneID = workspace.layout.focusedPaneID
        let session = try XCTUnwrap(workspace.browsers.session(for: paneID))
        let backend = BrowserFindBackend(session: session)
        session.currentURL = URL(string: "http://127.0.0.1:8080")

        XCTAssertTrue(workspace.findFocusedDocument())
        session.updateFindQuery("needle")
        backend.completeCall(at: 0, matchFound: true)
        let firstRequest = try XCTUnwrap(workspace.browserFindFocusRequest?.requestID)
        XCTAssertTrue(workspace.findFocusedDocument())
        XCTAssertNotEqual(workspace.browserFindFocusRequest?.requestID, firstRequest)
        XCTAssertEqual(backend.calls.map(\.query), ["needle"],
                       "Command-F on an open bar must only issue a fresh focus request")
    }

    func testDefaultBackendFindsTextInRealWebKitDocument() async throws {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        session.webView.loadHTMLString(
            "<html><head><title>Find Fixture</title></head><body>unique-native-needle</body></html>",
            baseURL: URL(string: "http://127.0.0.1:8080")
        )
        let loaded = await waitUntil {
            !session.webView.isLoading && session.webView.title == "Find Fixture"
        }
        XCTAssertTrue(loaded)
        session.currentURL = URL(string: "http://127.0.0.1:8080")
        XCTAssertTrue(session.showFind())
        session.updateFindQuery("unique-native-needle")
        let completed = await waitUntil { session.findMatchFound != nil }
        XCTAssertTrue(completed)
        XCTAssertEqual(session.findMatchFound, true)
    }

    func testMountedFieldRoutesReturnPreviousAndEscapeToExactBrowser() async throws {
        let workspace = WorkspaceStore()
        defer { _ = workspace.finishNativeClose() }
        workspace.add(.browser)
        let paneID = workspace.layout.focusedPaneID
        let session = try XCTUnwrap(workspace.browsers.session(for: paneID))
        let backend = BrowserFindBackend(session: session)
        session.currentURL = URL(string: "http://127.0.0.1:8080")
        XCTAssertTrue(workspace.findActiveBrowser())

        let host = NSHostingView(rootView: LocalPreviewActiveSessionView(
            workspace: workspace, paneID: paneID, session: session
        ))
        host.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        let window = makeWindow()
        window.contentView = host
        defer { window.orderOut(nil); window.close() }
        let activated = await activate(window)
        XCTAssertTrue(activated)
        host.layoutSubtreeIfNeeded()
        let mounted = await waitUntil {
            self.descendant(of: host, as: NativeBrowserFindTextField.self) != nil
        }
        XCTAssertTrue(mounted)
        let field = try XCTUnwrap(descendant(of: host, as: NativeBrowserFindTextField.self))
        let focused = await waitUntil { field.ownsInputFocus }
        XCTAssertTrue(focused)
        XCTAssertNil(workspace.browserFindFocusRequest)
        let coordinator = try XCTUnwrap(field.delegate as? NativeBrowserFindBarField.Coordinator)
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)

        session.findQuery = "needle"
        XCTAssertTrue(coordinator.control(
            field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))
        ))
        XCTAssertEqual(backend.calls.last?.backwards, false)
        XCTAssertTrue(coordinator.control(
            field, textView: editor, doCommandBy: #selector(NSResponder.insertLineBreak(_:))
        ))
        XCTAssertEqual(backend.calls.last?.backwards, true)

        XCTAssertTrue(coordinator.control(
            field, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))
        ))
        XCTAssertFalse(session.isFindPresented)
        XCTAssertTrue(window.firstResponder === session.webView)
    }

    func testNativeBrowserFindTextFieldRejectsUnownedInteraction() throws {
        let field = NativeBrowserFindTextField()
        var escaped = false

        field.update(
            text: "test",
            placeholder: "Find",
            focusRequestID: nil,
            isFocusRequestCurrent: { _ in false },
            admitsInteraction: { false }, // Not admitted
            onEscape: { escaped = true },
            onFocus: {},
            onRetired: { _ in }
        )

        XCTAssertFalse(field.ownsInputFocus)
        field.cancelOperation(nil)
        XCTAssertFalse(escaped, "cancelOperation must not fire onEscape when interaction is not admitted")

        field.dismantle()
    }

    func testDismantledFindFieldCannotRetireSuccessorRequest() throws {
        let workspace = WorkspaceStore()
        defer { _ = workspace.finishNativeClose() }
        workspace.add(.browser)
        let paneID = workspace.layout.focusedPaneID
        let session = try XCTUnwrap(workspace.browsers.session(for: paneID))
        session.currentURL = URL(string: "http://127.0.0.1:8080")
        let field = NativeBrowserFindTextField()

        XCTAssertTrue(workspace.findActiveBrowser())
        let owned = try XCTUnwrap(workspace.browserFindFocusRequest)
        field.update(
            text: "", placeholder: "Find", focusRequestID: owned.requestID,
            isFocusRequestCurrent: { workspace.browserFindFocusRequest?.requestID == $0 },
            admitsInteraction: { true }, onEscape: {}, onFocus: {},
            onRetired: { workspace.retireBrowserFindFocusRequest($0) }
        )
        XCTAssertTrue(workspace.findActiveBrowser())
        let successor = try XCTUnwrap(workspace.browserFindFocusRequest)
        XCTAssertNotEqual(successor.requestID, owned.requestID)

        field.dismantle()
        XCTAssertEqual(workspace.browserFindFocusRequest?.requestID, successor.requestID)
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        return window
    }

    private func activate(_ window: NSWindow) async -> Bool {
        let regular = NSApp.activationPolicy() == .regular || NSApp.setActivationPolicy(.regular)
        XCTAssertTrue(regular, "Native browser find fixtures require a regular application policy")
        guard regular else { return false }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        return await waitUntil { NSApp.isActive && window.isKeyWindow }
    }

    private func waitUntil(_ predicate: @MainActor () -> Bool,
                           timeout: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if predicate() { return true }
            for _ in 0..<64 {
                guard let event = NSApp.nextEvent(
                    matching: [.appKitDefined, .applicationDefined, .systemDefined], until: Date(), inMode: .default, dequeue: true
                ) else { break }
                NSApp.sendEvent(event)
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return predicate()
    }

    private func descendant<T: NSView>(of root: NSView, as type: T.Type) -> T? {
        if let match = root as? T { return match }
        for child in root.subviews {
            if let match = descendant(of: child, as: type) { return match }
        }
        return nil
    }
}

@MainActor
private final class BrowserFindBackend {
    struct Call {
        let query: String
        let backwards: Bool
        let completion: LocalPreviewSession.PageFindCompletion
    }

    private(set) var calls: [Call] = []

    init(session: LocalPreviewSession) {
        session.performPageFind = { [weak self] query, configuration, completion in
            self?.calls.append(Call(
                query: query, backwards: configuration.backwards, completion: completion
            ))
        }
    }

    func completeCall(at index: Int, matchFound: Bool) {
        calls[index].completion(matchFound)
    }
}

private actor BrowserFindDirectoryReader: ProjectDirectoryReading {
    func start(root: any ProjectReaderRootLease, binding: ProjectCursorBinding) async throws -> DirectoryPage {
        await root.close()
        let path = try binding.relativePath.appending(ProjectRawName(bytes: Data("FindFixture.swift".utf8)))
        let entry = try ProjectEntry(
            id: ProjectNodeID(grantID: binding.grantID, relativePath: path),
            kind: .regularFile,
            fileIdentity: ProjectFileIdentity(bytes: Data([8, 4]))
        )
        return try DirectoryPage(binding: binding, entries: [entry], nextCursor: nil, completeness: .complete)
    }

    func next(_ cursor: DirectoryCursor, expecting: ProjectCursorBinding) async throws -> DirectoryPage {
        throw ProjectError.invalidCursor
    }

    func close(_ cursor: DirectoryCursor) async {}
    func cancel(windowID: UUID, paneID: UUID) async {}
    func quiesce(windowID: UUID, paneID: UUID) async {}
    func shutdown() async {}
}

private struct BrowserFindContentAccess: ProjectContentAccessServing {
    func contentLease(
        authorization: ProjectFileReadAuthorization
    ) async throws -> any ProjectContentReadLease {
        try authorization.claimMint()
        try await authorization.validateOwner()
        return BrowserFindContentLease(authorization: authorization)
    }
}

private actor BrowserFindContentLease: ProjectContentReadLease {
    nonisolated let source: EditorSourceBinding
    nonisolated let descriptor: Int32 = -1
    private let authorization: ProjectFileReadAuthorization
    private var claimed = false
    private var closed = false

    init(authorization: ProjectFileReadAuthorization) {
        self.authorization = authorization
        source = authorization.source
    }

    func claim() async throws {
        guard !claimed, !closed else { throw ProjectError.cancelled }
        claimed = true
    }

    func validate() async throws {
        guard !closed else { throw ProjectError.cancelled }
        try await authorization.validateOwner()
    }

    func close() async {
        closed = true
    }
}

private struct BrowserFindContentReader: ProjectFileContentReading {
    func read(consuming lease: any ProjectContentReadLease) async throws -> EditorDocument {
        try await lease.claim()
        do {
            try await lease.validate()
            let document = EditorDocument(
                source: lease.source,
                baseline: try EditorTextCodec.decode(Data("browser find fixture".utf8))
            )
            await lease.close()
            return document
        } catch {
            await lease.close()
            throw error
        }
    }
}

private final class BrowserFindRefusingLoopbackEndpoint {
    private var descriptor: Int32
    let port: UInt16

    init() throws {
        let socketDescriptor = socket(AF_INET, SOCK_STREAM, 0)
        descriptor = socketDescriptor
        guard socketDescriptor >= 0 else { throw CocoaError(.fileReadUnknown) }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(socketDescriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            Darwin.close(descriptor)
            descriptor = -1
            throw CocoaError(.fileReadUnknown)
        }

        var addressSize = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(socketDescriptor, $0, &addressSize)
            }
        }
        guard named == 0 else {
            Darwin.close(descriptor)
            descriptor = -1
            throw CocoaError(.fileReadUnknown)
        }
        port = UInt16(bigEndian: address.sin_port)
        // Reserve an unrestricted ephemeral port until the test is ready to
        // release it immediately before the refused connection attempt.
    }

    func close() {
        if descriptor >= 0 {
            Darwin.close(descriptor)
            descriptor = -1
        }
    }

    deinit { close() }
}
