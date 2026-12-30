import AppKit
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class WorkspaceGoToLineTests: XCTestCase {
    private var previousActivationPolicy: NSApplication.ActivationPolicy?

    override func setUp() {
        super.setUp()
        guard isHostedAppKitEvidenceChild(self) else { return }
        _ = NSApplication.shared
        previousActivationPolicy = NSApp.activationPolicy()
        let regular = previousActivationPolicy == .regular || NSApp.setActivationPolicy(.regular)
        XCTAssertTrue(regular, "Go to Line fixtures require a regular application policy")
        if regular { NSApp.activate(ignoringOtherApps: true) }
    }

    override func tearDown() {
        if let previousActivationPolicy, previousActivationPolicy != NSApp.activationPolicy() {
            _ = NSApp.setActivationPolicy(previousActivationPolicy)
        }
        previousActivationPolicy = nil
        fflush(stdout)
        super.tearDown()
    }

    func testActualSheetNavigatesMixedEndingsUnicodeAndTrailingEmptyLineWithoutEditing() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        let f = try Fixture()
        defer { f.dispose() }
        let content = "first\r\n😀middle\rlast\n"
        try f.buffer.session.replaceText(content)
        try f.focusEditor()
        let starts = [0, 7, 16, 21]

        for (line, expectedLocation) in zip(1...4, starts) {
            let prompt = try f.presentPrompt()
            prompt.enter(String(line))
            XCTAssertTrue(prompt.go.isEnabled)
            prompt.go.performClick(nil)
            try f.requireSheetToEnd()
            let expected = NSRange(location: expectedLocation, length: 0)
            // The confirmation enqueues navigation on the main queue. Yield
            // the MainActor so that queue can run outside the XCTest task.
            let deadline = ContinuousClock.now + .seconds(2)
            while f.buffer.session.selectedRange != expected, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(f.buffer.session.selectedRange, expected,
                           "Line \(line) did not select UTF-16 offset \(expectedLocation) after the sheet closed")
            XCTAssertEqual(f.buffer.document.text, content)
            try f.focusEditor()
        }

        XCTAssertTrue(f.buffer.session.canUndo)
        XCTAssertTrue(f.buffer.session.undo(), "Navigation must not insert an undo item after the text replacement")
        XCTAssertEqual(f.buffer.document.text, "before")
    }

    func testActualSheetKeepsInvalidAndOverflowInputVisibleAndCancelPreservesSelection() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        let f = try Fixture(text: "one\ntwo\nthree")
        defer { f.dispose() }
        try f.focusEditor()
        f.textView.setSelectedRange(NSRange(location: 2, length: 2))
        let original = f.buffer.session.selectedRange
        let prompt = try f.presentPrompt()

        prompt.enter("not a line")
        XCTAssertFalse(prompt.go.isEnabled)
        XCTAssertTrue(prompt.message.contains("whole line number"))
        XCTAssertTrue(f.window.attachedSheet === prompt.sheet)

        prompt.enter(String(repeating: "9", count: 100))
        XCTAssertFalse(prompt.go.isEnabled)
        XCTAssertTrue(prompt.message.contains("too large"))
        XCTAssertTrue(f.window.attachedSheet === prompt.sheet)

        prompt.enter("4")
        XCTAssertFalse(prompt.go.isEnabled)
        XCTAssertTrue(prompt.message.contains("between 1 and 3"))
        prompt.cancel.performClick(nil)
        try f.requireSheetToEnd()
        XCTAssertEqual(f.buffer.session.selectedRange, original)
        XCTAssertEqual(f.buffer.document.text, "one\ntwo\nthree")
        XCTAssertFalse(f.buffer.session.canUndo)
    }

    func testConfirmationRejectsStaleTextSelectedOwnerAndNativeAttachment() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        let f = try Fixture(text: "one\ntwo\nthree")
        defer { f.dispose() }
        try f.focusEditor()

        var prompt = try f.presentPrompt()
        try f.buffer.session.replaceText("changed\ntext")
        let changedSelection = f.buffer.session.selectedRange
        prompt.enter("2")
        prompt.go.performClick(nil)
        try f.requireSheetToEnd()
        XCTAssertEqual(f.buffer.session.selectedRange, changedSelection, "A stale text capture must not navigate")

        let pane = try XCTUnwrap(f.workspace.projects?.editors.pane(paneID: f.paneID))
        let alternate = try pane.insert(
            EditorDocument(baseline: try EditorTextCodec.decode(Data("alternate\nowner".utf8))),
            displayName: "Alternate.swift"
        )
        defer { alternate.session.dispose() }
        try pane.select(f.buffer.id)
        try f.focusEditor()
        prompt = try f.presentPrompt()
        let beforeOwnerChange = f.buffer.session.selectedRange
        try pane.select(alternate.id)
        prompt.enter("1")
        prompt.go.performClick(nil)
        try f.requireSheetToEnd()
        XCTAssertEqual(f.buffer.session.selectedRange, beforeOwnerChange, "A changed selected buffer must not retarget")

        try pane.select(f.buffer.id)
        try f.focusEditor()
        prompt = try f.presentPrompt()
        let replacement = NativeEditorMountView(frame: f.host.frame)
        f.window.contentView?.addSubview(replacement)
        replacement.bind(f.buffer.session)
        defer { replacement.unbind() }
        prompt.enter("1")
        prompt.go.performClick(nil)
        try f.requireSheetToEnd()
        XCTAssertEqual(f.buffer.session.selectedRange, beforeOwnerChange,
                       "A replacement attachment cannot consume the old prompt")
    }

    func testAdmissionAndConfirmationRefuseCompositionReviewSuspensionClosureAndOtherKeyWindow() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        let f = try Fixture(text: "one\ntwo")
        defer { f.dispose() }
        try f.focusEditor()

        f.textView.setMarkedText("仮", selectedRange: NSRange(location: 1, length: 0),
                                 replacementRange: f.textView.selectedRange())
        XCTAssertFalse(f.workspace.canGoToLineInFocusedDocument)
        XCTAssertFalse(f.workspace.goToLineInFocusedDocument())
        f.textView.unmarkText()

        f.buffer.session.suspendEditing(true)
        XCTAssertFalse(f.workspace.canGoToLineInFocusedDocument)
        XCTAssertFalse(f.workspace.goToLineInFocusedDocument())
        f.buffer.session.suspendEditing(false)
        try f.focusEditor()

        let prompt = try f.presentPrompt()
        try f.buffer.session.replaceText("dirty\nreview")
        f.workspace.requestClose(f.paneID)
        XCTAssertTrue(f.workspace.hasPendingConfirmation)
        let selectionUnderReview = f.buffer.session.selectedRange
        prompt.enter("2")
        prompt.go.performClick(nil)
        try f.requireSheetToEnd()
        XCTAssertEqual(f.buffer.session.selectedRange, selectionUnderReview)
        f.workspace.cancelPendingChange(id: f.workspace.pendingChange?.id)

        try f.focusEditor()
        let inactivePrompt = try f.presentPrompt()
        let inactiveSelection = f.buffer.session.selectedRange
        let other = try f.makeOtherWindowKey()
        defer { other.orderOut(nil); other.close() }
        XCTAssertTrue(other.isKeyWindow)
        XCTAssertTrue(f.window.firstResponder === f.textView,
                      "The inactive editor can retain first responder without owning the key window")
        inactivePrompt.enter("2")
        inactivePrompt.go.performClick(nil)
        XCTAssertTrue(f.window.attachedSheet === inactivePrompt.sheet,
                      "A programmatic action on an inactive sheet must be rejected before ending it")
        XCTAssertEqual(f.buffer.session.selectedRange, inactiveSelection)
        XCTAssertTrue(other.isKeyWindow, "Rejected sheet confirmation must not steal key focus")
        f.window.endSheet(inactivePrompt.sheet, returnCode: .alertSecondButtonReturn)
        try f.requireSheetToEnd()

        XCTAssertFalse(f.workspace.canGoToLineInFocusedDocument)
        XCTAssertFalse(f.workspace.goToLineInFocusedDocument())
        XCTAssertTrue(other.isKeyWindow, "A rejected command must not take key focus from another window")

        f.buffer.session.dispose()
        XCTAssertFalse(f.workspace.canGoToLineInFocusedDocument)
        XCTAssertFalse(f.workspace.goToLineInFocusedDocument())
    }

    func testWorkspaceCallbackCannotRaceKeyWindowRestoration() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        let f = try Fixture(text: "one\ntwo")
        defer { f.dispose() }
        try f.focusEditor()
        let target = try XCTUnwrap(f.buffer.session.captureGoToLineTarget())
        let prompt = try f.presentPrompt()
        prompt.cancel.performClick(nil)
        try f.requireSheetToEnd()
        XCTAssertNil(NSApp.keyWindow)
        XCTAssertTrue(NSApp.mainWindow === f.window)

        let other = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 180, height: 100),
                             styleMask: [.titled], backing: .buffered, defer: false)
        other.isReleasedWhenClosed = false
        defer { other.orderOut(nil); other.close() }
        var callbackExecuted = false

        let restored = f.buffer.session.restoreGoToLineOriginIfUnowned(target: target) {
            callbackExecuted = true
            other.makeKeyAndOrderFront(nil)
            _ = Fixture.waitUntil { other.isKeyWindow }
            return true
        }
        XCTAssertTrue(callbackExecuted)
        XCTAssertFalse(restored)
        XCTAssertTrue(other.isKeyWindow, "A synchronous ownership callback cannot be followed by origin focus restoration")
    }

    func testClosingParentWindowBreaksPromptRetentionAndDoesNotNavigate() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        let f = try Fixture(text: "one\ntwo")
        defer { f.dispose() }
        try f.focusEditor()
        weak var retainedPrompt: NativeEditorGoToLinePrompt?
        try autoreleasepool {
            let prompt = try f.presentPrompt()
            let original = f.buffer.session.selectedRange
            retainedPrompt = prompt.field.delegate as? NativeEditorGoToLinePrompt
            XCTAssertNotNil(retainedPrompt)

            f.window.close()
            XCTAssertTrue(Fixture.waitUntil {
                f.window.attachedSheet == nil && prompt.sheet.sheetParent == nil
            })
            XCTAssertFalse(NSApp.modalWindow === prompt.sheet)
            XCTAssertNil(prompt.field.delegate)
            XCTAssertNil(prompt.field.target)
            XCTAssertNil(prompt.go.target)
            XCTAssertNil(prompt.cancel.target)
            XCTAssertEqual(f.buffer.session.selectedRange, original)
        }
        XCTAssertNil(retainedPrompt, "The prompt must not outlive the drained close scope")

        let next = try Fixture(text: "fresh")
        defer { next.dispose() }
        try next.focusEditor()
        XCTAssertTrue(next.window.isKeyWindow, "Closing a prompt must not leave an AppKit modal context behind")
    }
}

@MainActor
private final class GoToLinePromptFixture {
    let sheet: NSWindow
    let field: NSTextField
    let go: NSButton
    let cancel: NSButton
    var message: String {
        Self.descendants(sheet.contentView).compactMap { $0 as? NSTextField }
            .filter { $0 !== field }.map(\.stringValue).joined(separator: " ")
    }

    init(parent: NSWindow) throws {
        sheet = try XCTUnwrap(parent.attachedSheet)
        field = try XCTUnwrap(Self.descendants(sheet.contentView).compactMap { $0 as? NSTextField }
            .first { $0.identifier == NativeEditorGoToLinePrompt.inputIdentifier })
        let buttons = Self.descendants(sheet.contentView).compactMap { $0 as? NSButton }
        go = try XCTUnwrap(buttons.first { $0.title == "Go" })
        cancel = try XCTUnwrap(buttons.first { $0.title == "Cancel" })
    }

    func enter(_ value: String) {
        field.stringValue = value
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
    }

    private static func descendants(_ view: NSView?) -> [NSView] {
        guard let view else { return [] }
        return [view] + view.subviews.flatMap { descendants($0) }
    }
}

@MainActor
private final class Fixture {
    let workspace = WorkspaceStore()
    let window: NSWindow
    let paneID: UUID
    let buffer: EditorBufferStore
    let host = NativeEditorMountView(frame: NSRect(x: 0, y: 0, width: 320, height: 120))
    let textView: NativeEditorTextView

    init(text: String = "before") throws {
        workspace.projects = NativeProjectServices(profileID: LocalProfileID()).makeWindow()
        workspace.nativeCloseIsProtected = { true }
        workspace.requestPreset(.chatCode)
        paneID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .code })?.id)
        let document = EditorDocument(baseline: try EditorTextCodec.decode(Data(text.utf8)))
        buffer = try XCTUnwrap(workspace.projects).editors.insertCopy(
            document: document, displayName: "Lines.swift", paneID: paneID
        )
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 120))
        window = NSWindow(contentRect: root.bounds, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = root
        root.addSubview(host)
        host.bind(buffer.session)
        let scroll = try XCTUnwrap(host.subviews.first as? NSScrollView)
        textView = try XCTUnwrap(scroll.documentView as? NativeEditorTextView)
    }

    func focusEditor() throws {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        try Self.require("the fixture window to become key") { self.window.isKeyWindow }
        guard window.makeFirstResponder(textView), window.firstResponder === textView else {
            throw FixtureError.conditionFailed("the fixture editor to become first responder")
        }
        workspace.recordKeyboardFocus(paneID)
    }

    func presentPrompt() throws -> GoToLinePromptFixture {
        XCTAssertTrue(workspace.canGoToLineInFocusedDocument)
        guard workspace.goToLineInFocusedDocument() else {
            throw FixtureError.conditionFailed("the focused editor to admit Go to Line")
        }
        try Self.require("the Go to Line sheet to attach") { self.window.attachedSheet != nil }
        return try GoToLinePromptFixture(parent: window)
    }

    func requireSheetToEnd() throws {
        try Self.require("the Go to Line sheet to detach") { self.window.attachedSheet == nil }
    }

    func makeOtherWindowKey() throws -> NSWindow {
        let other = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 180, height: 100),
                             styleMask: [.titled], backing: .buffered, defer: false)
        other.isReleasedWhenClosed = false
        other.makeKeyAndOrderFront(nil)
        do {
            try Self.require("the second fixture window to become key") { other.isKeyWindow }
            return other
        } catch {
            other.close()
            throw error
        }
    }

    func dispose() {
        if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .alertSecondButtonReturn) }
        textView.unmarkText()
        host.unbind()
        buffer.session.dispose()
        window.orderOut(nil)
        window.close()
    }

    static func waitUntil(_ condition: () -> Bool) -> Bool {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition(), ContinuousClock.now < deadline {
            // AppKit window events drive activation; keyboard and menu input are not fixture actions.
            for _ in 0..<64 {
                guard let event = NSApp.nextEvent(matching: [.appKitDefined, .applicationDefined, .systemDefined], until: Date(),
                                                 inMode: .default, dequeue: true) else { break }
                switch event.type {
                case .appKitDefined, .applicationDefined, .systemDefined: NSApp.sendEvent(event)
                default: break
                }
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    static func require(_ expectation: String, _ condition: () -> Bool) throws {
        guard waitUntil(condition) else {
            let detail = "\(expectation) (active: \(NSApp.isActive), key window: \(NSApp.keyWindow != nil))"
            XCTFail("Go to Line fixture did not observe \(detail).")
            throw FixtureError.conditionFailed(detail)
        }
    }

    private enum FixtureError: LocalizedError {
        case conditionFailed(String)

        var errorDescription: String? {
            switch self {
            case .conditionFailed(let expectation):
                "Go to Line fixture did not observe \(expectation)."
            }
        }
    }
}
