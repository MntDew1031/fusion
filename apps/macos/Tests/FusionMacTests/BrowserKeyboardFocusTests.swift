import AppKit
import FusionCore
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor
final class BrowserKeyboardFocusTests: XCTestCase {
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

    func testNewBrowserTabRequestsAddressFocusForItsOwnPane() throws {
        let workspace = WorkspaceStore()
        defer { _ = workspace.finishNativeClose() }
        workspace.add(.browser)
        let sourceID = workspace.layout.focusedPaneID
        let create = try XCTUnwrap(workspace.browsers.onCreateNewTab)
        create(sourceID)
        let destinationID = workspace.layout.focusedPaneID
        XCTAssertNotEqual(destinationID, sourceID)
        XCTAssertEqual(workspace.browserAddressFocusRequest?.paneID, destinationID)
    }

    func testFocusedBrowserDisabledWhenActivePaneIsCode() async {
        let workspace = WorkspaceStore()
        defer { _ = workspace.finishNativeClose() }

        workspace.add(.code)
        let codePane = workspace.layout.panes.first { $0.kind == .code }!
        workspace.focus(codePane.id)

        XCTAssertEqual(workspace.layout.focusedPaneID, codePane.id)
        XCTAssertNil(workspace.focusedBrowserPaneID)
        XCTAssertNil(workspace.focusedBrowserSession)
        XCTAssertFalse(workspace.canFocusActiveBrowserAddress)
        XCTAssertFalse(workspace.canActiveBrowserGoBack)
        XCTAssertFalse(workspace.canActiveBrowserGoForward)

        workspace.focusActiveBrowserAddress()
        XCTAssertNil(workspace.browserAddressFocusRequest)
    }

    func testFocusedBrowserDisabledWhenActivePaneIsChat() async {
        let workspace = WorkspaceStore()
        defer { _ = workspace.finishNativeClose() }

        let chatPane = workspace.layout.panes.first { $0.kind == .chat }!
        workspace.focus(chatPane.id)

        XCTAssertNil(workspace.focusedBrowserPaneID)
        XCTAssertFalse(workspace.canFocusActiveBrowserAddress)
        XCTAssertFalse(workspace.canActiveBrowserGoBack)
        XCTAssertFalse(workspace.canActiveBrowserGoForward)
    }

    func testFocusedBrowserDisabledWhenPendingProjectForgetConfirmation() async throws {
        let services = NativeProjectServices(profileID: LocalProfileID())
        let workspace = WorkspaceStore()
        workspace.projects = services.makeWindow()
        defer { _ = workspace.finishNativeClose() }

        workspace.add(.browser)
        let browserID = workspace.layout.focusedPaneID
        XCTAssertEqual(workspace.focusedBrowserPaneID, browserID)
        workspace.focusActiveBrowserAddress()
        XCTAssertNotNil(workspace.browserAddressFocusRequest)

        let projectRecord = try ProjectGrantRecord(
            ownerID: LocalProfileID(), revision: 1, bookmark: Data([1]),
            displayName: "Synthetic saved folder", createdAt: .distantFuture, updatedAt: .distantFuture
        )
        workspace.requestProjectForget(projectRecord)
        XCTAssertTrue(workspace.hasPendingConfirmation)
        XCTAssertTrue(workspace.isConfirmingProjectForget)
        XCTAssertNotNil(workspace.pendingProjectForget)
        XCTAssertNil(workspace.browserAddressFocusRequest)
        XCTAssertNil(workspace.focusedBrowserPaneID)
        XCTAssertNil(workspace.focusedBrowserSession)
        XCTAssertFalse(workspace.canFocusActiveBrowserAddress)
        XCTAssertFalse(workspace.canActiveBrowserGoBack)
        XCTAssertFalse(workspace.canActiveBrowserGoForward)

        workspace.focusActiveBrowserAddress()
        XCTAssertNil(workspace.browserAddressFocusRequest)

        let intent = try XCTUnwrap(workspace.pendingProjectForget)
        workspace.cancelProjectForget(intent.id)
        XCTAssertFalse(workspace.hasPendingConfirmation)
        XCTAssertEqual(workspace.focusedBrowserPaneID, browserID)
        XCTAssertTrue(workspace.canFocusActiveBrowserAddress)
    }

    func testOutstandingAddressRequestIsRetiredDuringQuickOpenAndCannotReplay() async throws {
        let workspace = WorkspaceStore()
        defer { _ = workspace.finishNativeClose() }
        workspace.add(.browser)
        let browserID = workspace.layout.focusedPaneID
        let session = try XCTUnwrap(workspace.browsers.session(for: browserID))

        let window = makeWindow()
        let field = NativeBrowserAddressTextField()
        window.contentView = field
        defer { window.orderOut(nil); window.close() }
        let becameKey = await activate(window)
        XCTAssertTrue(becameKey)

        workspace.focusActiveBrowserAddress()
        let requestID = try XCTUnwrap(workspace.browserAddressFocusRequest?.requestID)
        workspace.quickOpen.isPresented = true
        var focused = false
        field.update(
            text: "https://example.com", placeholder: "Search", focusRequestID: requestID,
            isFocusRequestCurrent: { id in
                workspace.browserAddressFocusRequest?.requestID == id &&
                    workspace.admitsBrowserInteraction(paneID: browserID, session: session)
            },
            admitsInteraction: {
                workspace.admitsBrowserInteraction(paneID: browserID, session: session)
            },
            onEscape: {}, onFocus: { focused = true },
            onRetired: { workspace.retireBrowserAddressFocusRequest($0) }
        )
        await settleMainActor()

        XCTAssertNil(workspace.browserAddressFocusRequest)
        XCTAssertFalse(focused)

        workspace.quickOpen.isPresented = false
        field.update(
            text: "https://example.com", placeholder: "Search",
            focusRequestID: workspace.browserAddressFocusRequest?.requestID,
            isFocusRequestCurrent: { _ in true }, admitsInteraction: { true },
            onEscape: {}, onFocus: { focused = true }, onRetired: { _ in }
        )
        await settleMainActor()
        XCTAssertFalse(focused, "Closing Quick Open must not reimport the retired Command-L request")
    }

    func testFocusedBrowserDisabledDuringWorkspaceCloseDrain() async {
        let workspace = WorkspaceStore()
        workspace.add(.browser)
        let browserID = workspace.layout.focusedPaneID
        XCTAssertEqual(workspace.focusedBrowserPaneID, browserID)
        XCTAssertTrue(workspace.canFocusActiveBrowserAddress)

        workspace.focusActiveBrowserAddress()
        XCTAssertNotNil(workspace.browserAddressFocusRequest)
        let closeTask = workspace.finishNativeClose()
        XCTAssertTrue(workspace.isClosed)
        XCTAssertNil(workspace.focusedBrowserPaneID)
        XCTAssertFalse(workspace.canFocusActiveBrowserAddress)
        XCTAssertNil(workspace.browserAddressFocusRequest)
        _ = await closeTask?.value
    }

    func testMultiPaneBrowserFocusIsolationAndSynchronousClearingOnPaneTransition() async throws {
        let workspace = WorkspaceStore()
        defer { _ = workspace.finishNativeClose() }
        workspace.add(.browser)
        workspace.add(.browser)

        let browserPanes = workspace.layout.panes.filter { $0.kind == .browser }
        XCTAssertEqual(browserPanes.count, 2)
        let paneA = browserPanes[0], paneB = browserPanes[1]
        let sessionA = try XCTUnwrap(workspace.browsers.session(for: paneA.id))
        let sessionB = try XCTUnwrap(workspace.browsers.session(for: paneB.id))

        workspace.focus(paneA.id)
        workspace.focusActiveBrowserAddress()
        let tokenA = workspace.browserAddressFocusRequest?.requestID
        XCTAssertTrue(workspace.admitsBrowserInteraction(paneID: paneA.id, session: sessionA))
        XCTAssertFalse(workspace.admitsBrowserInteraction(paneID: paneB.id, session: sessionB))

        workspace.focus(paneB.id)
        XCTAssertNil(workspace.browserAddressFocusRequest)
        XCTAssertFalse(workspace.admitsBrowserInteraction(paneID: paneA.id, session: sessionA))
        XCTAssertTrue(workspace.admitsBrowserInteraction(paneID: paneB.id, session: sessionB))

        workspace.focusActiveBrowserAddress()
        XCTAssertEqual(workspace.browserAddressFocusRequest?.paneID, paneB.id)
        XCTAssertNotEqual(tokenA, workspace.browserAddressFocusRequest?.requestID)
    }

    func testPageClickFocusSynchronouslyClearsAddressFocusRequest() async {
        let workspace = WorkspaceStore()
        defer { _ = workspace.finishNativeClose() }

        workspace.add(.browser)
        let browserID = workspace.layout.focusedPaneID
        workspace.focusActiveBrowserAddress()
        XCTAssertNotNil(workspace.browserAddressFocusRequest)

        workspace.recordKeyboardFocus(browserID)
        XCTAssertNil(workspace.browserAddressFocusRequest)
    }

    func testMountedLosingPaneCannotRetireNewerRequestOwnedByOtherPane() async throws {
        let workspace = WorkspaceStore()
        defer { _ = workspace.finishNativeClose() }
        workspace.add(.browser)
        workspace.add(.browser)
        let panes = workspace.layout.panes.filter { $0.kind == .browser }
        let paneA = panes[0], paneB = panes[1]
        let sessionA = try XCTUnwrap(workspace.browsers.session(for: paneA.id))
        let sessionB = try XCTUnwrap(workspace.browsers.session(for: paneB.id))
        workspace.focus(paneA.id)

        let hostA = NSHostingView(rootView: LocalPreviewActiveSessionView(
            workspace: workspace, paneID: paneA.id, session: sessionA
        ))
        // Keep B's retained view mounted off-window so its address field cannot
        // consume B's request while A's losing-focus observer is under test.
        let hostB = NSHostingView(rootView: LocalPreviewActiveSessionView(
            workspace: workspace, paneID: paneB.id, session: sessionB
        ))
        hostA.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        hostB.frame = hostA.frame
        hostB.layoutSubtreeIfNeeded()

        let window = makeWindow()
        window.contentView = hostA
        defer { window.orderOut(nil); window.close() }
        let becameKey = await activate(window)
        XCTAssertTrue(becameKey)
        await settleMainActor()

        workspace.focus(paneB.id)
        workspace.focusActiveBrowserAddress()
        let requestB = try XCTUnwrap(workspace.browserAddressFocusRequest)
        XCTAssertEqual(requestB.paneID, paneB.id)

        await settleMainActor()
        XCTAssertEqual(workspace.browserAddressFocusRequest?.requestID, requestB.requestID,
                       "Pane A's delayed losing-focus callback must not clear pane B's newer request")
    }

    func testMountedRepresentableDismantleRetiresOwnedRequestAndReplacementCannotReplay() async throws {
        let workspace = WorkspaceStore()
        defer { _ = workspace.finishNativeClose() }
        workspace.add(.browser)
        let paneID = workspace.layout.focusedPaneID
        let session = try XCTUnwrap(workspace.browsers.session(for: paneID))

        func root(showField: Bool) -> BrowserAddressLifecycleHarness {
            BrowserAddressLifecycleHarness(showField: showField, workspace: workspace,
                                           paneID: paneID, session: session)
        }

        let host = NSHostingView(rootView: root(showField: true))
        host.frame = NSRect(x: 0, y: 0, width: 500, height: 60)
        host.layoutSubtreeIfNeeded()
        let mounted = await waitUntil { self.descendant(of: host, as: NativeBrowserAddressTextField.self) != nil }
        XCTAssertTrue(mounted)
        let original = try XCTUnwrap(descendant(of: host, as: NativeBrowserAddressTextField.self))

        workspace.focusActiveBrowserAddress()
        XCTAssertNotNil(workspace.browserAddressFocusRequest)
        // Force updateNSView while off-window; the field owns the request but
        // intentionally waits for attachment rather than attempting focus.
        host.rootView = root(showField: true)
        host.layoutSubtreeIfNeeded()
        await settleMainActor()
        XCTAssertTrue(descendant(of: host, as: NativeBrowserAddressTextField.self) === original)
        XCTAssertNotNil(workspace.browserAddressFocusRequest)

        host.rootView = root(showField: false)
        host.layoutSubtreeIfNeeded()
        await settleMainActor()
        XCTAssertNil(workspace.browserAddressFocusRequest,
                     "dismantleNSView must retire the exact request owned by its field")

        host.rootView = root(showField: true)
        host.layoutSubtreeIfNeeded()
        let remounted = await waitUntil {
            guard let replacement = self.descendant(of: host, as: NativeBrowserAddressTextField.self) else { return false }
            return replacement !== original
        }
        XCTAssertTrue(remounted)
        XCTAssertNil(workspace.browserAddressFocusRequest,
                     "A replacement representable must not import a dismantled field's request")

        let window = makeWindow()
        let root = NSView(frame: window.contentView?.bounds ?? host.bounds)
        let sentinel = KeyboardFocusSentinelView(frame: NSRect(x: 0, y: 0, width: 1, height: 1))
        root.addSubview(sentinel)
        window.contentView = root
        defer { window.orderOut(nil); window.close() }
        let becameKey = await activate(window)
        XCTAssertTrue(becameKey)
        XCTAssertTrue(window.makeFirstResponder(sentinel))
        XCTAssertTrue(window.firstResponder === sentinel)
        // Establish unrelated focus before attachment so the fixture cannot
        // hide a replay by restoring the sentinel after the field stole focus.
        root.addSubview(host)
        host.layoutSubtreeIfNeeded()
        await settleMainActor()
        let replacement = try XCTUnwrap(descendant(of: host, as: NativeBrowserAddressTextField.self))
        XCTAssertTrue(window.firstResponder === sentinel,
                      "Attaching the replacement must retain an unrelated first responder")
        XCTAssertFalse(replacement.ownsInputFocus,
                       "Attaching the replacement must not replay the dismantled request")
    }

    func testDismantledFieldCannotRetireNewerStoreRequest() async throws {
        let workspace = WorkspaceStore()
        defer { _ = workspace.finishNativeClose() }
        workspace.add(.browser)
        let field = NativeBrowserAddressTextField()

        workspace.focusActiveBrowserAddress()
        let ownedRequest = try XCTUnwrap(workspace.browserAddressFocusRequest)
        field.update(
            text: "https://example.com", placeholder: "Search", focusRequestID: ownedRequest.requestID,
            isFocusRequestCurrent: { workspace.browserAddressFocusRequest?.requestID == $0 },
            admitsInteraction: { true }, onEscape: {}, onFocus: {},
            onRetired: { workspace.retireBrowserAddressFocusRequest($0) }
        )

        workspace.focusActiveBrowserAddress()
        let successor = try XCTUnwrap(workspace.browserAddressFocusRequest)
        XCTAssertNotEqual(successor.requestID, ownedRequest.requestID)

        field.dismantle()
        XCTAssertEqual(workspace.browserAddressFocusRequest?.requestID, successor.requestID,
                       "Exact-ID retirement must preserve a successor the old field never owned")
    }

    func testQueuedAddressFocusRetiresAfterKeyWindowLossAndDoesNotReplayOnRekey() async throws {
        let workspace = WorkspaceStore()
        defer { _ = workspace.finishNativeClose() }
        workspace.add(.browser)
        let browserID = workspace.layout.focusedPaneID
        let session = try XCTUnwrap(workspace.browsers.session(for: browserID))

        let origin = makeWindow(), other = makeWindow()
        let field = NativeBrowserAddressTextField()
        origin.contentView = field
        defer {
            origin.orderOut(nil)
            origin.close()
            other.orderOut(nil)
            other.close()
        }
        let originBecameKey = await activate(origin)
        XCTAssertTrue(originBecameKey)

        workspace.focusActiveBrowserAddress()
        let requestID = try XCTUnwrap(workspace.browserAddressFocusRequest?.requestID)
        var focusCount = 0
        field.update(
            text: "https://example.com", placeholder: "Search", focusRequestID: requestID,
            isFocusRequestCurrent: { workspace.browserAddressFocusRequest?.requestID == $0 },
            admitsInteraction: {
                workspace.admitsBrowserInteraction(paneID: browserID, session: session)
            },
            onEscape: {}, onFocus: { focusCount += 1 },
            onRetired: { workspace.retireBrowserAddressFocusRequest($0) }
        )

        // The focus request is queued above. Move key ownership before its main-queue callback executes.
        other.makeKeyAndOrderFront(nil)
        let otherBecameKey = await waitUntil { other.isKeyWindow }
        XCTAssertTrue(otherBecameKey)
        await settleMainActor()
        XCTAssertEqual(focusCount, 0)
        XCTAssertNil(workspace.browserAddressFocusRequest)

        origin.makeKeyAndOrderFront(nil)
        let originRekeyed = await waitUntil { origin.isKeyWindow }
        XCTAssertTrue(originRekeyed)
        field.update(
            text: "https://example.com", placeholder: "Search",
            focusRequestID: workspace.browserAddressFocusRequest?.requestID,
            isFocusRequestCurrent: { _ in true }, admitsInteraction: { true },
            onEscape: {}, onFocus: { focusCount += 1 }, onRetired: { _ in }
        )
        await settleMainActor()
        XCTAssertEqual(focusCount, 0, "Re-keying must not revive the retired request")
    }

    func testNativeAddressFieldRealEntryFocusRetiresOneShotRequest() async throws {
        let workspace = WorkspaceStore()
        defer { _ = workspace.finishNativeClose() }
        workspace.add(.browser)
        let browserID = workspace.layout.focusedPaneID
        let session = try XCTUnwrap(workspace.browsers.session(for: browserID))

        let window = makeWindow()
        let field = NativeBrowserAddressTextField()
        window.contentView = field
        defer { window.orderOut(nil); window.close() }
        let becameKey = await activate(window)
        XCTAssertTrue(becameKey)

        workspace.focusActiveBrowserAddress()
        let requestID = try XCTUnwrap(workspace.browserAddressFocusRequest?.requestID)
        var focusRecorded = false
        field.update(
            text: "https://example.com", placeholder: "Search", focusRequestID: requestID,
            isFocusRequestCurrent: { workspace.browserAddressFocusRequest?.requestID == $0 },
            admitsInteraction: {
                workspace.admitsBrowserInteraction(paneID: browserID, session: session)
            },
            onEscape: {}, onFocus: { focusRecorded = true },
            onRetired: { workspace.retireBrowserAddressFocusRequest($0) }
        )
        await settleMainActor()

        XCTAssertNil(workspace.browserAddressFocusRequest)
        XCTAssertTrue(focusRecorded)
        XCTAssertTrue(field.ownsInputFocus)
    }

    func testNativeAddressEscapeRequiresExactFirstResponder() async throws {
        let workspace = WorkspaceStore()
        defer { _ = workspace.finishNativeClose() }
        workspace.add(.browser)
        let browserID = workspace.layout.focusedPaneID
        let session = try XCTUnwrap(workspace.browsers.session(for: browserID))

        let window = makeWindow()
        let container = NSView()
        let field = NativeBrowserAddressTextField()
        let other = NSTextField(string: "Other input")
        container.addSubview(field)
        container.addSubview(other)
        field.frame = NSRect(x: 0, y: 0, width: 300, height: 24)
        other.frame = NSRect(x: 0, y: 40, width: 300, height: 24)
        window.contentView = container
        defer { window.orderOut(nil); window.close() }
        let becameKey = await activate(window)
        XCTAssertTrue(becameKey)

        var escapeCount = 0
        field.update(
            text: "https://example.com", placeholder: "Search", focusRequestID: nil,
            isFocusRequestCurrent: { _ in false },
            admitsInteraction: {
                workspace.admitsBrowserInteraction(paneID: browserID, session: session)
            },
            onEscape: { escapeCount += 1 }, onFocus: {}, onRetired: { _ in }
        )

        XCTAssertTrue(window.makeFirstResponder(other))
        field.cancelOperation(nil)
        XCTAssertEqual(escapeCount, 0, "An unfocused address field must not handle Escape")

        field.selectText(nil)
        XCTAssertTrue(field.ownsInputFocus)
        field.cancelOperation(nil)
        XCTAssertEqual(escapeCount, 1)
    }

    func testMountedCoordinatorRoutesReturnAndEscapeOnlyFromItsCurrentFieldEditor() async throws {
        let workspace = WorkspaceStore()
        defer { _ = workspace.finishNativeClose() }
        workspace.add(.browser)
        let paneID = workspace.layout.focusedPaneID
        let session = try XCTUnwrap(workspace.browsers.session(for: paneID))
        var submitCount = 0, escapeCount = 0
        let root = BrowserAddressLifecycleHarness(
            showField: true, workspace: workspace, paneID: paneID, session: session,
            onSubmit: { submitCount += 1 }, onEscape: { escapeCount += 1 }
        )
        let host = NSHostingView(rootView: root)
        host.frame = NSRect(x: 0, y: 0, width: 500, height: 60)
        let window = makeWindow()
        window.contentView = host
        defer { window.orderOut(nil); window.close() }
        let becameKey = await activate(window)
        XCTAssertTrue(becameKey)
        host.layoutSubtreeIfNeeded()
        let mounted = await waitUntil { self.descendant(of: host, as: NativeBrowserAddressTextField.self) != nil }
        XCTAssertTrue(mounted)
        let field = try XCTUnwrap(descendant(of: host, as: NativeBrowserAddressTextField.self))
        let coordinator = try XCTUnwrap(field.delegate as? NativeBrowserAddressBarField.Coordinator)

        field.selectText(nil)
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        XCTAssertTrue(field.ownsInputFocus)
        XCTAssertTrue(coordinator.control(field, textView: editor,
                                          doCommandBy: #selector(NSResponder.insertNewline(_:))))
        XCTAssertEqual(submitCount, 1)

        let other = NSTextField(string: "Other input")
        host.addSubview(other)
        XCTAssertTrue(window.makeFirstResponder(other))
        XCTAssertFalse(coordinator.control(field, textView: editor,
                                           doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        XCTAssertEqual(escapeCount, 0)

        field.selectText(nil)
        let currentEditor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        XCTAssertTrue(coordinator.control(field, textView: currentEditor,
                                          doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        XCTAssertEqual(escapeCount, 1)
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
        XCTAssertTrue(regular, "Native browser keyboard fixtures require a regular application policy")
        guard regular else { return false }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        return await waitUntil { NSApp.isActive && window.isKeyWindow }
    }

    private func settleMainActor(turns: Int = 20) async {
        for _ in 0..<turns { await Task.yield() }
    }

    private func waitUntil(_ predicate: @MainActor () -> Bool,
                           timeout: Duration = .seconds(2)) async -> Bool {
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
private final class KeyboardFocusSentinelView: NSView {
    override var acceptsFirstResponder: Bool { true }
}

@MainActor
private struct BrowserAddressLifecycleHarness: View {
    let showField: Bool
    let workspace: WorkspaceStore
    let paneID: UUID
    let session: LocalPreviewSession
    var onSubmit: () -> Void = {}
    var onEscape: () -> Void = {}

    var body: some View {
        Group {
            if showField {
                NativeBrowserAddressBarField(
                    workspace: workspace, paneID: paneID, session: session,
                    text: .constant("https://example.com"), placeholder: "Search",
                    focusRequestID: workspace.browserAddressFocusRequest?.paneID == paneID
                        ? workspace.browserAddressFocusRequest?.requestID : nil,
                    isFocusRequestCurrent: { requestID in
                        workspace.browserAddressFocusRequest?.paneID == paneID &&
                            workspace.browserAddressFocusRequest?.requestID == requestID &&
                            workspace.admitsBrowserInteraction(paneID: paneID, session: session)
                    },
                    admitsInteraction: {
                        workspace.admitsBrowserInteraction(paneID: paneID, session: session)
                    },
                    onSubmit: onSubmit, onEscape: onEscape,
                    onFocus: { workspace.recordKeyboardFocus(paneID) },
                    onRetired: { workspace.retireBrowserAddressFocusRequest($0) }
                )
            } else {
                Color.clear
            }
        }
    }
}
