import AppKit
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class WorkspaceCompletionTests: XCTestCase {
    private var previousActivationPolicy: NSApplication.ActivationPolicy?

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        previousActivationPolicy = NSApp.activationPolicy()
        let regular = previousActivationPolicy == .regular || NSApp.setActivationPolicy(.regular)
        XCTAssertTrue(regular, "Native completion command fixtures require a regular application policy")
        if regular { NSApp.activate(ignoringOtherApps: true) }
    }

    override func tearDown() {
        if let previousActivationPolicy, previousActivationPolicy != NSApp.activationPolicy() {
            _ = NSApp.setActivationPolicy(previousActivationPolicy)
        }
        previousActivationPolicy = nil
        super.tearDown()
    }

    func testRoutesOnlyToSelectedKeyWindowEditorAndNeverMovesFocus() throws {
        let fixture = try Fixture(secondCodePane: true)
        defer { fixture.dispose() }

        try fixture.focus(fixture.firstText, paneID: fixture.firstPaneID)
        let selection = fixture.first.session.selectedRange
        XCTAssertTrue(fixture.workspace.canCompleteFocusedDocument)
        XCTAssertTrue(fixture.workspace.completeFocusedDocument())
        XCTAssertTrue(fixture.window.firstResponder === fixture.firstText)
        XCTAssertEqual(fixture.first.session.selectedRange, selection)
        XCTAssertEqual(fixture.first.document.text, "printValue pri")
        XCTAssertEqual(fixture.second?.document.text, "privateValue pri")

        let second = try XCTUnwrap(fixture.second)
        let secondText = try XCTUnwrap(fixture.secondText)
        var presentationInvalidated = false
        withObservationTracking { _ = fixture.workspace.canCompleteFocusedDocument } onChange: {
            MainActor.assumeIsolated { presentationInvalidated = true }
        }
        XCTAssertTrue(fixture.window.makeFirstResponder(secondText))
        XCTAssertTrue(presentationInvalidated, "Responder loss must invalidate menu presentation")
        XCTAssertEqual(fixture.workspace.layout.focusedPaneID, fixture.firstPaneID)
        XCTAssertFalse(fixture.workspace.canCompleteFocusedDocument)
        XCTAssertFalse(fixture.workspace.completeFocusedDocument())
        XCTAssertEqual(second.document.text, "privateValue pri")

        fixture.workspace.selectWorkTab(id: try XCTUnwrap(fixture.secondPaneID))
        XCTAssertTrue(fixture.workspace.canCompleteFocusedDocument)
        XCTAssertTrue(fixture.workspace.completeFocusedDocument())
        XCTAssertTrue(fixture.window.firstResponder === secondText)
        XCTAssertEqual(fixture.first.document.text, "printValue pri")

        var keyPresentationInvalidated = false
        withObservationTracking { _ = fixture.workspace.canCompleteFocusedDocument } onChange: {
            MainActor.assumeIsolated { keyPresentationInvalidated = true }
        }
        let otherWindow = try fixture.makeOtherWindowKey()
        defer { otherWindow.orderOut(nil); otherWindow.close() }
        XCTAssertTrue(keyPresentationInvalidated, "Key-window loss must invalidate menu presentation")
        XCTAssertFalse(fixture.window.isKeyWindow)
        XCTAssertTrue(otherWindow.isKeyWindow)
        XCTAssertTrue(fixture.window.firstResponder === secondText,
                      "An inactive window can retain an editor first responder")
        XCTAssertFalse(fixture.workspace.canCompleteFocusedDocument)
        XCTAssertFalse(fixture.workspace.completeFocusedDocument())
        otherWindow.orderOut(nil)
        try fixture.focus(secondText, paneID: try XCTUnwrap(fixture.secondPaneID))

        fixture.workspace.recordKeyboardFocus(fixture.chatPaneID)
        XCTAssertFalse(fixture.workspace.canCompleteFocusedDocument)
        XCTAssertFalse(fixture.workspace.completeFocusedDocument())
        fixture.workspace.add(.terminal)
        XCTAssertFalse(fixture.workspace.canCompleteFocusedDocument)
        XCTAssertFalse(fixture.workspace.completeFocusedDocument())
    }

    func testRejectsPendingReviewCompositionSuspensionUnmountReadOnlyAndDisposedSessions() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        try fixture.focus(fixture.firstText, paneID: fixture.firstPaneID)

        fixture.workspace.nativeCompositionIsClear = { false }
        XCTAssertFalse(fixture.workspace.canCompleteFocusedDocument)
        XCTAssertFalse(fixture.workspace.completeFocusedDocument())
        fixture.workspace.nativeCompositionIsClear = { true }

        let pane = try XCTUnwrap(fixture.workspace.projects?.editors.pane(paneID: fixture.firstPaneID))
        let alternate = try pane.insert(
            EditorDocument(baseline: try EditorTextCodec.decode(Data("alternate pri".utf8))),
            displayName: "Alternate.swift"
        )
        defer { alternate.session.dispose() }
        try pane.select(fixture.first.id)
        var callbackError: (any Error)?
        fixture.workspace.nativeCompositionIsClear = {
            do { try pane.select(alternate.id) } catch { callbackError = error }
            return true
        }
        XCTAssertFalse(fixture.workspace.completeFocusedDocument(),
                       "A composition callback cannot route to the target it invalidated")
        XCTAssertNil(callbackError)
        XCTAssertTrue(pane.selectedBuffer === alternate)
        XCTAssertEqual(fixture.first.document.text, "printValue pri")
        fixture.workspace.nativeCompositionIsClear = { true }
        try pane.select(fixture.first.id)
        try fixture.focus(fixture.firstText, paneID: fixture.firstPaneID)

        fixture.firstText.setMarkedText("仮", selectedRange: NSRange(location: 1, length: 0),
                                        replacementRange: fixture.firstText.selectedRange())
        XCTAssertFalse(fixture.workspace.canCompleteFocusedDocument)
        XCTAssertFalse(fixture.workspace.completeFocusedDocument())
        fixture.firstText.unmarkText()

        fixture.first.session.suspendEditing(true)
        XCTAssertFalse(fixture.workspace.canCompleteFocusedDocument)
        XCTAssertFalse(fixture.workspace.completeFocusedDocument())
        fixture.first.session.suspendEditing(false)

        try fixture.first.session.replaceText("dirty pri")
        fixture.workspace.requestClose(fixture.firstPaneID)
        XCTAssertNotNil(fixture.workspace.pendingChange)
        XCTAssertFalse(fixture.workspace.canCompleteFocusedDocument)
        XCTAssertFalse(fixture.workspace.completeFocusedDocument())
        fixture.workspace.cancelPendingChange(id: fixture.workspace.pendingChange?.id)

        let readOnly = NativeEditorSession(
            document: EditorDocument(baseline: try EditorTextCodec.decode(Data("preview pri".utf8))),
            mode: .readOnlySnapshot
        )
        let readOnlyHost = NativeEditorMountView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        fixture.window.contentView?.addSubview(readOnlyHost)
        readOnlyHost.bind(readOnly)
        defer { readOnlyHost.unbind(); readOnly.dispose() }
        let readOnlyText = try Fixture.textView(readOnlyHost)
        XCTAssertTrue(fixture.window.makeFirstResponder(readOnlyText))
        XCTAssertFalse(readOnly.canCompleteCode)
        XCTAssertFalse(readOnly.completeCode(isCurrent: { true }))
        XCTAssertFalse(fixture.workspace.completeFocusedDocument())

        readOnlyHost.unbind()
        XCTAssertFalse(readOnly.canCompleteCode)
        XCTAssertFalse(readOnly.completeCode(isCurrent: { true }))
        readOnly.dispose()
        XCTAssertFalse(readOnly.canCompleteCode)
        XCTAssertFalse(readOnly.completeCode(isCurrent: { true }))

        fixture.firstHost.unbind()
        XCTAssertFalse(fixture.workspace.canCompleteFocusedDocument)
        XCTAssertFalse(fixture.workspace.completeFocusedDocument())
    }

    func testPreviewAndMissingSelectionBlockCompletionUntilOriginalEditorIsAgainCurrent() async throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        try fixture.focus(fixture.firstText, paneID: fixture.firstPaneID)
        XCTAssertTrue(fixture.workspace.canCompleteFocusedDocument)

        let owner = try XCTUnwrap(fixture.workspace.projects)
        let preview = try XCTUnwrap(owner.filePreview)
        let grantID = ProjectGrantID()
        let selection = ProjectSelectionContext(
            requestID: UUID(), windowID: owner.windowID, profileID: LocalProfileID(), grantID: grantID,
            grantRevision: 1, rootIdentity: try ProjectFileIdentity(bytes: Data([1])),
            displayName: "Preview", persistence: .sessionOnly
        )
        let entry = try ProjectEntry(
            id: ProjectNodeID(grantID: grantID, relativePath: ProjectRelativePath(components: [
                ProjectRawName(bytes: Data("Preview.swift".utf8))
            ])),
            kind: .regularFile,
            fileIdentity: try ProjectFileIdentity(bytes: Data([2]))
        )
        XCTAssertTrue(preview.request(selection: selection, entry: entry, paneID: fixture.firstPaneID,
                                      authorityEpoch: UUID(), isCurrent: { true }))
        let consent = try XCTUnwrap(preview.consent)
        XCTAssertTrue(preview.confirmConsent(id: consent.id))
        await preview.drain()
        XCTAssertEqual(preview.state, .preview)
        // AppKit can move key-window focus while the fixture awaits the read.
        // Check the preview gate with the original editor otherwise ready.
        try fixture.focus(fixture.firstText, paneID: fixture.firstPaneID)
        XCTAssertFalse(fixture.workspace.canCompleteFocusedDocument)
        XCTAssertFalse(fixture.workspace.completeFocusedDocument())
        preview.closePreview()
        XCTAssertEqual(preview.state, .idle)
        XCTAssertTrue(fixture.workspace.canCompleteFocusedDocument)

        fixture.workspace.add(.code)
        XCTAssertNil(owner.editors.pane(paneID: fixture.workspace.layout.focusedPaneID)?.selectedBuffer)
        XCTAssertFalse(fixture.workspace.canCompleteFocusedDocument)
        XCTAssertFalse(fixture.workspace.completeFocusedDocument())
    }

    func testFrozenAndClosedWorkspaceRejectCompletion() async throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        try fixture.focus(fixture.firstText, paneID: fixture.firstPaneID)
        XCTAssertTrue(fixture.workspace.canCompleteFocusedDocument)
        XCTAssertTrue(fixture.workspace.requestNativeWindowClose(retry: {}))
        XCTAssertTrue(fixture.workspace.isInputFrozen)
        XCTAssertFalse(fixture.workspace.canCompleteFocusedDocument)
        XCTAssertFalse(fixture.workspace.completeFocusedDocument())
        let close = fixture.workspace.finishNativeClose()
        XCTAssertTrue(fixture.workspace.isClosed)
        XCTAssertFalse(fixture.workspace.canCompleteFocusedDocument)
        XCTAssertFalse(fixture.workspace.completeFocusedDocument())
        _ = await close?.value
    }

    func testUnmountPublishesOnlyAfterReplacementCanSurviveReentrantBinding() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        try fixture.focus(fixture.firstText, paneID: fixture.firstPaneID)
        let replacement = NativeEditorMountView(frame: fixture.firstHost.frame)
        fixture.window.contentView?.addSubview(replacement)
        defer { replacement.unbind() }

        var rebound = false
        withObservationTracking { _ = fixture.first.session.completionFocusRevision } onChange: {
            MainActor.assumeIsolated {
                replacement.bind(fixture.first.session)
                rebound = true
            }
        }
        fixture.firstHost.unbind()

        XCTAssertTrue(rebound)
        XCTAssertTrue(try Fixture.textView(replacement) === fixture.firstText)
        XCTAssertTrue(fixture.firstHost.subviews.isEmpty)
        XCTAssertFalse(fixture.first.session.isClosed)
    }
}

@MainActor
private final class Fixture {
    let workspace = WorkspaceStore()
    let window: NSWindow
    let chatPaneID: UUID
    let firstPaneID: UUID
    let secondPaneID: UUID?
    let first: EditorBufferStore
    let second: EditorBufferStore?
    let firstHost = NativeEditorMountView(frame: NSRect(x: 0, y: 0, width: 350, height: 280))
    let secondHost: NativeEditorMountView?
    let firstText: NativeEditorTextView
    let secondText: NativeEditorTextView?

    init(secondCodePane: Bool = false) throws {
        let services = NativeProjectServices(
            profileID: LocalProfileID(), contentAccess: CompletionPreviewAccess(),
            fileContentReader: CompletionPreviewReader()
        )
        workspace.projects = services.makeWindow()
        workspace.nativeCloseIsProtected = { true }
        workspace.requestPreset(.chatCode)
        chatPaneID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .chat })?.id)
        firstPaneID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .code })?.id)
        if secondCodePane {
            workspace.add(.code)
            secondPaneID = workspace.layout.focusedPaneID
            workspace.selectWorkTab(id: firstPaneID)
        } else {
            secondPaneID = nil
        }

        let firstDocument = EditorDocument(baseline: try EditorTextCodec.decode(Data("printValue pri".utf8)))
        first = try XCTUnwrap(workspace.projects).editors.insertCopy(
            document: firstDocument, displayName: "First.swift", paneID: firstPaneID
        )
        first.session.configureLanguage(fileName: "First.swift")
        if let secondPaneID {
            let secondDocument = EditorDocument(baseline: try EditorTextCodec.decode(Data("privateValue pri".utf8)))
            second = try XCTUnwrap(workspace.projects).editors.insertCopy(
                document: secondDocument, displayName: "Second.swift", paneID: secondPaneID
            )
            second?.session.configureLanguage(fileName: "Second.swift")
            secondHost = NativeEditorMountView(frame: NSRect(x: 350, y: 0, width: 350, height: 280))
        } else {
            second = nil
            secondHost = nil
        }

        let root = NSView(frame: NSRect(x: 0, y: 0, width: 700, height: 280))
        window = NSWindow(contentRect: root.bounds, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = root
        root.addSubview(firstHost)
        firstHost.bind(first.session)
        if let secondHost, let second { root.addSubview(secondHost); secondHost.bind(second.session) }
        firstText = try Self.textView(firstHost)
        secondText = try secondHost.map(Self.textView)
    }

    func focus(_ textView: NativeEditorTextView, paneID: UUID) throws {
        guard activate(), window.makeFirstResponder(textView), window.firstResponder === textView else {
            throw FixtureError.couldNotFocus
        }
        workspace.recordKeyboardFocus(paneID)
    }

    @discardableResult
    private func activate() -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        return Self.waitUntilKey(window)
    }

    func makeOtherWindowKey() throws -> NSWindow {
        let other = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 180, height: 100),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        other.isReleasedWhenClosed = false
        other.makeKeyAndOrderFront(nil)
        guard Self.waitUntilKey(other) else {
            other.close()
            throw FixtureError.couldNotFocus
        }
        return other
    }

    private static func waitUntilKey(_ target: NSWindow) -> Bool {
        let deadline = Date().addingTimeInterval(1)
        while !target.isKeyWindow, Date() < deadline {
            for _ in 0..<64 {
                guard let event = NSApp.nextEvent(matching: [.appKitDefined, .applicationDefined, .systemDefined], until: Date(), inMode: .default, dequeue: true) else { break }
                NSApp.sendEvent(event)
            }
            RunLoop.current.run(until: min(deadline, Date().addingTimeInterval(0.01)))
        }
        return target.isKeyWindow
    }

    func dispose() {
        firstText.unmarkText(); secondText?.unmarkText()
        firstHost.unbind(); secondHost?.unbind()
        first.session.dispose(); second?.session.dispose()
        window.orderOut(nil); window.close()
    }

    static func textView(_ host: NativeEditorMountView) throws -> NativeEditorTextView {
        let scroll = try XCTUnwrap(host.subviews.first as? NSScrollView)
        return try XCTUnwrap(scroll.documentView as? NativeEditorTextView)
    }

    private enum FixtureError: Error { case couldNotFocus }
}

private actor CompletionPreviewAccess: ProjectContentAccessServing {
    func contentLease(authorization: ProjectFileReadAuthorization) async throws -> any ProjectContentReadLease {
        CompletionPreviewLease(source: authorization.source)
    }
}

private actor CompletionPreviewLease: ProjectContentReadLease {
    nonisolated let source: EditorSourceBinding
    nonisolated let descriptor: Int32 = -1
    private var claimed = false
    private var closed = false

    init(source: EditorSourceBinding) { self.source = source }
    func claim() throws {
        guard !claimed, !closed else { throw ProjectError.cancelled }
        claimed = true
    }
    func validate() throws { guard claimed, !closed else { throw ProjectError.cancelled } }
    func close() { closed = true }
}

private actor CompletionPreviewReader: ProjectFileContentReading {
    func read(consuming lease: any ProjectContentReadLease) async throws -> EditorDocument {
        try await lease.claim()
        try await lease.validate()
        let document = EditorDocument(
            source: lease.source,
            baseline: try EditorTextCodec.decode(Data("let preview = true\n".utf8))
        )
        await lease.close()
        return document
    }
}
