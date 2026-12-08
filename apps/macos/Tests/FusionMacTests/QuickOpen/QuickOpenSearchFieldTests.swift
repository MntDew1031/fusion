import AppKit
import XCTest
@testable import FusionMac

@MainActor
final class QuickOpenSearchFieldTests: XCTestCase {
    private let noReplacement = NSRange(location: NSNotFound, length: 0)

    func testAttachedActiveFieldClaimsWindowFocusAndPublishesQueryChanges() async throws {
        let fixture = SearchFieldFixture()
        defer { fixture.close() }
        let callbacks = SearchFieldCallbacks()

        fixture.configure(callbacks: callbacks)
        await fixture.settle()

        let editor = try XCTUnwrap(fixture.field.currentEditor() as? NSTextView)
        XCTAssertTrue(fixture.window.firstResponder === editor)
        XCTAssertFalse(fixture.window.firstResponder === fixture.priorResponder)

        fixture.field.stringValue = "WorkspaceStore"
        fixture.field.controlTextDidChange(
            Notification(name: NSControl.textDidChangeNotification, object: fixture.field)
        )
        XCTAssertEqual(callbacks.changes, ["WorkspaceStore"])
    }

    func testReadyFieldClaimsFocusSynchronouslyBeforeAcceptingMoreInput() throws {
        let fixture = SearchFieldFixture()
        defer { fixture.close() }
        fixture.configure(callbacks: SearchFieldCallbacks())
        let editor = try XCTUnwrap(fixture.field.currentEditor())
        XCTAssertTrue(fixture.window.firstResponder === editor)
        XCTAssertFalse(fixture.window.firstResponder === fixture.priorResponder)
    }

    func testInvalidatedOrInactiveQueuedFocusCannotStealFirstResponder() async {
        let invalidated = SearchFieldFixture()
        let invalidatedCallbacks = SearchFieldCallbacks()
        invalidated.field.frame.size.width = 0
        invalidated.configure(callbacks: invalidatedCallbacks)
        invalidated.field.invalidate()
        invalidated.field.frame.size.width = 420
        await invalidated.settle()
        XCTAssertTrue(invalidated.window.firstResponder === invalidated.priorResponder)
        invalidated.close()

        let inactive = SearchFieldFixture()
        let inactiveCallbacks = SearchFieldCallbacks()
        inactiveCallbacks.isActive = false
        inactive.configure(callbacks: inactiveCallbacks)
        await inactive.settle()
        XCTAssertTrue(inactive.window.firstResponder === inactive.priorResponder)
        inactive.close()
    }

    func testConfigureRefreshDoesNotReclaimFocusAfterInitialClaim() async throws {
        let fixture = SearchFieldFixture()
        defer { fixture.close() }
        let callbacks = SearchFieldCallbacks()
        fixture.configure(callbacks: callbacks)
        await fixture.settle()
        XCTAssertTrue(fixture.field.currentEditor() === fixture.window.firstResponder)

        XCTAssertTrue(fixture.window.makeFirstResponder(fixture.priorResponder))
        XCTAssertTrue(fixture.window.firstResponder === fixture.priorResponder)
        fixture.configure(query: "refreshed", callbacks: callbacks)
        await fixture.settle()

        XCTAssertTrue(fixture.window.firstResponder === fixture.priorResponder)
        XCTAssertNil(fixture.field.currentEditor())
        XCTAssertEqual(fixture.field.stringValue, "refreshed")
    }

    func testReturnArrowsAndEscapeAreConsumedByOwnedFieldEditor() async throws {
        let fixture = SearchFieldFixture()
        defer { fixture.close() }
        let callbacks = SearchFieldCallbacks()
        fixture.configure(query: "", callbacks: callbacks)
        await fixture.settle()
        let editor = try XCTUnwrap(fixture.field.currentEditor() as? NSTextView)

        XCTAssertTrue(fixture.field.control(
            fixture.field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))
        ), "Return with an empty result/query state must still be consumed locally")
        XCTAssertTrue(fixture.field.control(
            fixture.field, textView: editor, doCommandBy: #selector(NSResponder.moveDown(_:))
        ))
        XCTAssertTrue(fixture.field.control(
            fixture.field, textView: editor, doCommandBy: #selector(NSResponder.moveUp(_:))
        ))
        XCTAssertTrue(fixture.field.control(
            fixture.field, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))
        ))

        XCTAssertEqual(callbacks.opens, 1)
        XCTAssertEqual(callbacks.nexts, 1)
        XCTAssertEqual(callbacks.previous, 1)
        XCTAssertEqual(callbacks.cancels, 1)
    }

    func testMarkedTextIsNeitherRewrittenNorHandledAsACommand() async throws {
        let fixture = SearchFieldFixture()
        defer { fixture.close() }
        let callbacks = SearchFieldCallbacks()
        fixture.configure(query: "before", callbacks: callbacks)
        await fixture.settle()
        let editor = try XCTUnwrap(fixture.field.currentEditor() as? NSTextView)

        editor.setMarkedText(
            "に",
            selectedRange: NSRange(location: 1, length: 0),
            replacementRange: noReplacement
        )
        XCTAssertTrue(editor.hasMarkedText())
        let composingText = editor.string

        fixture.configure(query: "replacement from observation", callbacks: callbacks)
        XCTAssertTrue(editor.hasMarkedText())
        XCTAssertEqual(editor.string, composingText)

        let selectors = [
            #selector(NSResponder.insertNewline(_:)),
            #selector(NSResponder.moveDown(_:)),
            #selector(NSResponder.moveUp(_:)),
            #selector(NSResponder.cancelOperation(_:))
        ]
        for selector in selectors {
            XCTAssertFalse(fixture.field.control(fixture.field, textView: editor, doCommandBy: selector))
        }
        XCTAssertEqual(callbacks.opens, 0)
        XCTAssertEqual(callbacks.nexts, 0)
        XCTAssertEqual(callbacks.previous, 0)
        XCTAssertEqual(callbacks.cancels, 0)
        editor.unmarkText()
    }

    func testForeignFieldEditorIsRefusedWithoutDispatchingCallbacks() async throws {
        let fixture = SearchFieldFixture()
        defer { fixture.close() }
        let callbacks = SearchFieldCallbacks()
        fixture.configure(callbacks: callbacks)
        await fixture.settle()

        let foreign = NSTextField(frame: NSRect(x: 250, y: 20, width: 180, height: 28))
        fixture.container.addSubview(foreign)
        XCTAssertTrue(fixture.window.makeFirstResponder(foreign))
        let foreignEditor = try XCTUnwrap(foreign.currentEditor() as? NSTextView)
        XCTAssertTrue(fixture.window.firstResponder === foreignEditor)

        XCTAssertFalse(fixture.field.control(
            fixture.field, textView: foreignEditor, doCommandBy: #selector(NSResponder.insertNewline(_:))
        ))
        XCTAssertEqual(callbacks.opens, 0)
        XCTAssertTrue(fixture.window.firstResponder === foreignEditor)
    }

    func testStaleOriginAllowsOwnedEscapeButRejectsOpenAndRetiredCancellation() throws {
        let fixture = SearchFieldFixture()
        defer { fixture.close() }
        let callbacks = SearchFieldCallbacks()
        fixture.configure(callbacks: callbacks)
        let editor = try XCTUnwrap(fixture.field.currentEditor() as? NSTextView)
        callbacks.isActive = false
        XCTAssertFalse(fixture.field.control(fixture.field, textView: editor,
            doCommandBy: #selector(NSResponder.insertNewline(_:))))
        XCTAssertEqual(callbacks.opens, 0)
        XCTAssertTrue(fixture.field.control(fixture.field, textView: editor,
            doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        XCTAssertEqual(callbacks.cancels, 1)
        callbacks.canCancel = false
        XCTAssertFalse(fixture.field.control(fixture.field, textView: editor,
            doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        XCTAssertEqual(callbacks.cancels, 1)
    }
}

@MainActor
private final class SearchFieldCallbacks {
    var isActive = true
    var canCancel = true
    var changes: [String] = []
    var opens = 0
    var nexts = 0
    var previous = 0
    var cancels = 0
}

@MainActor
private final class SearchFieldFixture {
    let window: NSWindow
    let container: NSView
    let priorResponder: NSTextView
    let field: QuickOpenNativeSearchField

    init() {
        _ = NSApplication.shared
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 160),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        container = NSView(frame: window.contentView?.bounds ?? NSRect(x: 0, y: 0, width: 520, height: 160))
        priorResponder = NSTextView(frame: NSRect(x: 20, y: 70, width: 200, height: 50))
        field = QuickOpenNativeSearchField()
        field.frame = NSRect(x: 20, y: 20, width: 420, height: 28)
        container.addSubview(priorResponder)
        container.addSubview(field)
        window.contentView = container
        container.layoutSubtreeIfNeeded()
        XCTAssertTrue(window.makeFirstResponder(priorResponder))
        XCTAssertTrue(window.firstResponder === priorResponder)
    }

    func configure(query: String = "", callbacks: SearchFieldCallbacks) {
        field.configure(
            query: query,
            isActive: { callbacks.isActive },
            canCancel: { callbacks.canCancel },
            onChange: { callbacks.changes.append($0) },
            onOpen: { callbacks.opens += 1 },
            onNext: { callbacks.nexts += 1 },
            onPrevious: { callbacks.previous += 1 },
            onCancel: { callbacks.cancels += 1 }
        )
    }

    func settle() async {
        container.layoutSubtreeIfNeeded()
        window.update()
        try? await Task.sleep(for: .milliseconds(20))
        container.layoutSubtreeIfNeeded()
        window.update()
    }

    func close() {
        if let editor = window.firstResponder as? NSTextView, editor.hasMarkedText() {
            editor.unmarkText()
        }
        field.invalidate()
        window.makeFirstResponder(nil)
        window.contentView = nil
        window.orderOut(nil)
    }
}
