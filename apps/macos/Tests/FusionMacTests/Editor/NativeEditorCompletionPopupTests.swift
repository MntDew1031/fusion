import AppKit
import XCTest
@testable import FusionMac

/// Same-window AppKit fixture only. It does not open Fusion or exercise an
/// installed completion UI.
@MainActor
final class NativeEditorCompletionPopupTests: XCTestCase {
    private var previousActivationPolicy: NSApplication.ActivationPolicy?

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        previousActivationPolicy = NSApp.activationPolicy()
        let regularApplication = previousActivationPolicy == .regular || NSApp.setActivationPolicy(.regular)
        XCTAssertTrue(regularApplication, "Native completion fixtures require a regular application policy")
        if regularApplication { NSApp.activate(ignoringOtherApps: true) }
    }

    override func tearDown() {
        if let previousActivationPolicy, previousActivationPolicy != NSApp.activationPolicy() {
            _ = NSApp.setActivationPolicy(previousActivationPolicy)
        }
        previousActivationPolicy = nil
        super.tearDown()
    }

    func testRejectsInvalidInputsPreservesEditorFocusAndDuplicateRowsKeepIndices() throws {
        let popup = NativeEditorCompletionPopup()
        let unattached = NSTextView(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
        XCTAssertFalse(popup.present(labels: ["value"], truncated: false, relativeTo: .zero, in: unattached,
                                    onAccept: { _ in }, onDismiss: {}))

        let fixture = PopupFixture()
        defer { fixture.close() }
        XCTAssertFalse(popup.present(labels: [], truncated: false, relativeTo: fixture.anchor.bounds, in: fixture.anchor,
                                    onAccept: { _ in }, onDismiss: {}))
        XCTAssertFalse(popup.present(labels: Array(repeating: "value", count: 257), truncated: false,
                                    relativeTo: fixture.anchor.bounds, in: fixture.anchor,
                                    onAccept: { _ in }, onDismiss: {}))

        var accepted: [Int] = []
        XCTAssertTrue(popup.present(labels: ["same", "same", "other"], truncated: false,
                                   relativeTo: fixture.anchor.bounds, in: fixture.anchor,
                                   onAccept: { accepted.append($0) }, onDismiss: {}))
        XCTAssertTrue(popup.isVisible)
        XCTAssertTrue(fixture.window.firstResponder === fixture.anchor)
        let overlay = try XCTUnwrap(fixture.window.contentView?.subviews.first {
            $0.identifier == NSUserInterfaceItemIdentifier("FusionCompletionPopup")
        })
        let suggestions = try XCTUnwrap(overlay.subviews.compactMap { $0 as? NSScrollView }.first?.documentView)
        XCTAssertEqual(suggestions.identifier, NSUserInterfaceItemIdentifier("FusionCompletionSuggestions"))
        XCTAssertEqual(popup.selectedIndex, 0)
        popup.moveSelection(by: 1)
        XCTAssertEqual(popup.selectedIndex, 1)
        XCTAssertTrue(popup.acceptSelection())
        XCTAssertEqual(accepted, [1])
        XCTAssertFalse(popup.isVisible)
    }

    func testSelectionBoundsAcceptanceDismissalAndReplacementClearCallbacks() throws {
        let fixture = PopupFixture()
        defer { fixture.close() }
        let popup = NativeEditorCompletionPopup()
        var oldAccepted = 0, oldDismissed = 0, accepted: [Int] = [], dismissed = 0
        XCTAssertTrue(popup.present(labels: ["old"], truncated: false, relativeTo: fixture.anchor.bounds, in: fixture.anchor,
                                   onAccept: { _ in oldAccepted += 1 }, onDismiss: { oldDismissed += 1 }))
        XCTAssertTrue(popup.present(labels: ["one", "two", "three"], truncated: true,
                                   relativeTo: fixture.anchor.bounds, in: fixture.anchor,
                                   onAccept: { accepted.append($0) }, onDismiss: { dismissed += 1 }))
        XCTAssertEqual(oldAccepted, 0); XCTAssertEqual(oldDismissed, 0)
        popup.moveSelection(by: Int.max)
        XCTAssertEqual(popup.selectedIndex, 2)
        popup.moveSelection(by: Int.min)
        XCTAssertEqual(popup.selectedIndex, 0)
        XCTAssertTrue(popup.acceptSelection())
        XCTAssertFalse(popup.acceptSelection())
        XCTAssertEqual(accepted, [0]); XCTAssertEqual(dismissed, 0)
        XCTAssertEqual(oldAccepted, 0); XCTAssertEqual(oldDismissed, 0)

        XCTAssertTrue(popup.present(labels: ["dismiss"], truncated: false, relativeTo: fixture.anchor.bounds, in: fixture.anchor,
                                   onAccept: { _ in XCTFail("Dismissed popup accepted") }, onDismiss: { dismissed += 1 }))
        popup.dismiss()
        popup.dismiss()
        XCTAssertEqual(dismissed, 0, "Explicit teardown must clear callbacks rather than invoke stale UI work")
        XCTAssertFalse(popup.isVisible)
    }

    func testOriginKeyRoutingConsumesRecognizedUnmodifiedKeysAndTypingPasses() throws {
        let fixture = PopupFixture()
        defer { fixture.close() }
        let popup = NativeEditorCompletionPopup()
        var accepted: [Int] = [], dismissed = 0
        func present() {
            XCTAssertTrue(popup.present(labels: ["one", "two"], truncated: false, relativeTo: fixture.anchor.bounds,
                                       in: fixture.anchor, onAccept: { accepted.append($0) }, onDismiss: { dismissed += 1 }))
        }

        present()
        XCTAssertNil(popup.handle(key(.keyDown, code: 125, characters: "", in: fixture.window)))
        XCTAssertEqual(popup.selectedIndex, 1)
        XCTAssertNil(popup.handle(key(.keyDown, code: 126, characters: "", in: fixture.window)))
        XCTAssertEqual(popup.selectedIndex, 0)
        let overlay = try XCTUnwrap(fixture.window.contentView?.subviews.first {
            $0.identifier == NSUserInterfaceItemIdentifier("FusionCompletionPopup")
        })
        let overlayCenter = overlay.convert(
            NSPoint(x: overlay.bounds.midX, y: overlay.bounds.midY),
            to: nil
        )
        let keyUp = key(.keyUp, code: 125, characters: "", in: fixture.window, location: overlayCenter)
        XCTAssertTrue(popup.handle(keyUp) === keyUp)
        XCTAssertTrue(popup.isVisible)
        XCTAssertNil(popup.handle(key(.keyDown, code: 36, characters: "\r", in: fixture.window)))
        XCTAssertEqual(accepted, [0]); XCTAssertFalse(popup.isVisible)

        present()
        XCTAssertNil(popup.handle(key(.keyDown, code: 48, characters: "\t", in: fixture.window)))
        XCTAssertEqual(accepted, [0, 0])

        present()
        XCTAssertNil(popup.handle(key(.keyDown, code: 53, characters: "\u{1B}", in: fixture.window)))
        XCTAssertEqual(dismissed, 1)

        present()
        let ordinary = key(.keyDown, code: 0, characters: "a", in: fixture.window)
        XCTAssertTrue(popup.handle(ordinary) === ordinary)
        XCTAssertFalse(popup.isVisible)
        XCTAssertEqual(dismissed, 2)

        present()
        let modified = key(.keyDown, code: 125, characters: "", in: fixture.window, modifiers: .command)
        XCTAssertTrue(popup.handle(modified) === modified)
        XCTAssertFalse(popup.isVisible)
        XCTAssertEqual(dismissed, 3)
    }

    func testUnrelatedWindowAndMarkedTextKeepEventForOriginatingIME() throws {
        let fixture = PopupFixture()
        let other = PopupFixture()
        defer { fixture.close(); other.close() }
        fixture.activate()
        XCTAssertTrue(fixture.window.isKeyWindow)
        let popup = NativeEditorCompletionPopup()
        var dismissed = 0
        XCTAssertTrue(popup.present(labels: ["value"], truncated: false, relativeTo: fixture.anchor.bounds, in: fixture.anchor,
                                   onAccept: { _ in }, onDismiss: { dismissed += 1 }))
        let unrelated = key(.keyDown, code: 125, characters: "", in: other.window)
        XCTAssertTrue(popup.handle(unrelated) === unrelated)
        XCTAssertTrue(popup.isVisible); XCTAssertEqual(dismissed, 0)

        fixture.anchor.setMarkedText("仮", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 0, length: 0))
        XCTAssertTrue(fixture.anchor.hasMarkedText())
        let ime = key(.keyDown, code: 0, characters: "a", in: fixture.window)
        XCTAssertTrue(popup.handle(ime) === ime)
        XCTAssertFalse(popup.isVisible)
        XCTAssertTrue(fixture.anchor.hasMarkedText(), "Popup dismissal must not alter IME composition")
        XCTAssertEqual(dismissed, 1)
        fixture.anchor.unmarkText()
    }

    func testPresentRejectsInactiveOriginEvenWhenItRetainsFirstResponder() {
        let origin = PopupFixture()
        let other = PopupFixture()
        defer { origin.close(); other.close() }
        other.activate()
        XCTAssertTrue(other.window.isKeyWindow)
        XCTAssertFalse(origin.window.isKeyWindow)
        XCTAssertTrue(origin.window.firstResponder === origin.anchor)

        let popup = NativeEditorCompletionPopup()
        XCTAssertFalse(popup.present(labels: ["value"], truncated: false,
                                    relativeTo: origin.anchor.bounds, in: origin.anchor,
                                    onAccept: { _ in }, onDismiss: {}))
        XCTAssertFalse(popup.isVisible)
        XCTAssertTrue(origin.window.firstResponder === origin.anchor)
    }

    func testWindowNotificationsDismissAndGeometryStaysWithinNormalAndSmallBounds() throws {
        for fixture in [PopupFixture(width: 500, height: 300), PopupFixture(width: 140, height: 120)] {
            defer { fixture.close() }
            fixture.activate()
            XCTAssertTrue(fixture.window.isKeyWindow)
            let popup = NativeEditorCompletionPopup()
            var dismissed = 0
            XCTAssertTrue(popup.present(labels: ["one", "two", "three"], truncated: false,
                                       relativeTo: fixture.anchor.bounds, in: fixture.anchor,
                                       onAccept: { _ in }, onDismiss: { dismissed += 1 }))
            let overlay = try XCTUnwrap(fixture.window.contentView?.subviews.first {
                $0.identifier == NSUserInterfaceItemIdentifier("FusionCompletionPopup")
            })
            let safeArea = try XCTUnwrap(fixture.window.contentView).bounds.insetBy(dx: 8, dy: 8)
            XCTAssertTrue(safeArea.contains(overlay.frame))
            XCTAssertTrue(fixture.window.firstResponder === fixture.anchor)
            popup.dismiss()
            XCTAssertEqual(dismissed, 0)
        }

        let fixture = PopupFixture()
        defer { fixture.close() }
        for notification in [NSWindow.didResizeNotification, NSWindow.didResignKeyNotification, NSWindow.willCloseNotification] {
            let popup = NativeEditorCompletionPopup()
            var dismissed = 0
            XCTAssertTrue(popup.present(labels: ["value"], truncated: false, relativeTo: fixture.anchor.bounds, in: fixture.anchor,
                                       onAccept: { _ in }, onDismiss: { dismissed += 1 }))
            NotificationCenter.default.post(name: notification, object: fixture.window)
            XCTAssertFalse(popup.isVisible)
            XCTAssertEqual(dismissed, 1)
        }

        let keyLossFixture = PopupFixture()
        let other = PopupFixture()
        defer { keyLossFixture.close(); other.close() }
        keyLossFixture.activate()
        XCTAssertTrue(keyLossFixture.window.isKeyWindow)
        let keyLossPopup = NativeEditorCompletionPopup()
        var keyLossDismissed = 0
        XCTAssertTrue(keyLossPopup.present(labels: ["value"], truncated: false,
                                           relativeTo: keyLossFixture.anchor.bounds, in: keyLossFixture.anchor,
                                           onAccept: { _ in }, onDismiss: { keyLossDismissed += 1 }))
        other.activate()
        XCTAssertTrue(other.window.isKeyWindow)
        XCTAssertFalse(keyLossFixture.window.isKeyWindow)
        XCTAssertFalse(keyLossPopup.isVisible)
        XCTAssertEqual(keyLossDismissed, 1, "Actual key-window loss must dismiss once")
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: keyLossFixture.window)
        XCTAssertEqual(keyLossDismissed, 1, "Dismissal removes the key-loss observer")

        let closingFixture = PopupFixture()
        defer { closingFixture.close() }
        let closingPopup = NativeEditorCompletionPopup()
        var closingDismissed = 0
        XCTAssertTrue(closingPopup.present(labels: ["value"], truncated: false,
                                           relativeTo: closingFixture.anchor.bounds, in: closingFixture.anchor,
                                           onAccept: { _ in }, onDismiss: { closingDismissed += 1 }))
        closingFixture.window.close()
        XCTAssertFalse(closingPopup.isVisible)
        XCTAssertEqual(closingDismissed, 1)
    }

    func testNativePopupCachesBitmapForLocalVisualInspection() throws {
        let fixture = PopupFixture()
        defer { fixture.close() }
        let popup = NativeEditorCompletionPopup()
        XCTAssertTrue(popup.present(labels: ["count", "contains(where:)", "compactMap"], truncated: true,
                                   relativeTo: fixture.anchor.bounds, in: fixture.anchor,
                                   onAccept: { _ in }, onDismiss: {}))
        let overlay = try XCTUnwrap(fixture.window.contentView?.subviews.first {
            $0.identifier == NSUserInterfaceItemIdentifier("FusionCompletionPopup")
        })
        fixture.window.contentView?.layoutSubtreeIfNeeded()
        overlay.displayIfNeeded()
        let table = try XCTUnwrap(overlay.subviews.compactMap { $0 as? NSScrollView }.first?.documentView as? NSTableView)
        XCTAssertEqual(table.selectedRow, 0)
        XCTAssertTrue(try XCTUnwrap(table.rowView(atRow: 0, makeIfNecessary: true)).isSelected)
        let image = try XCTUnwrap(overlay.bitmapImageRepForCachingDisplay(in: overlay.bounds))
        overlay.cacheDisplay(in: overlay.bounds, to: image)
        let data = try XCTUnwrap(image.representation(using: .png, properties: [:]))
        let output = URL(fileURLWithPath: "/private/tmp/fusion-completion-popup.png")
        try data.write(to: output, options: .atomic)
        XCTAssertGreaterThan(data.count, 0)
        popup.dismiss()
    }

    private func key(
        _ type: NSEvent.EventType,
        code: UInt16,
        characters: String,
        in window: NSWindow,
        modifiers: NSEvent.ModifierFlags = [],
        location: NSPoint = NSPoint(x: 20, y: 20)
    ) -> NSEvent {
        try! XCTUnwrap(NSEvent.keyEvent(with: type, location: location, modifierFlags: modifiers,
                                        timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: window.windowNumber, context: nil,
                                        characters: characters, charactersIgnoringModifiers: characters,
                                        isARepeat: false, keyCode: code))
    }
}

@MainActor
private final class PopupFixture {
    let window: NSWindow
    let anchor: NSTextView

    init(width: CGFloat = 500, height: CGFloat = 300) {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        anchor = NSTextView(frame: NSRect(x: 20, y: max(12, height - 54), width: min(240, width - 40), height: 28))
        anchor.isEditable = true; anchor.isSelectable = true; anchor.string = "anchor"
        root.addSubview(anchor)
        window = NSWindow(contentRect: root.bounds, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = root
        if !activate() {
            XCTFail("Completion popup fixture did not become the active key window")
        }
    }

    @discardableResult
    func activate() -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(anchor)
        let deadline = Date().addingTimeInterval(1)
        while (!NSApp.isActive || !window.isKeyWindow || !window.isMainWindow), Date() < deadline {
            for _ in 0..<64 {
                guard let event = NSApp.nextEvent(matching: [.appKitDefined, .applicationDefined, .systemDefined], until: Date(), inMode: .default, dequeue: true) else { break }
                NSApp.sendEvent(event)
            }
            RunLoop.current.run(until: min(deadline, Date().addingTimeInterval(0.01)))
        }
        return NSApp.isActive && window.isKeyWindow && window.isMainWindow
    }

    func close() {
        anchor.unmarkText()
        window.orderOut(nil)
        window.close()
    }
}
