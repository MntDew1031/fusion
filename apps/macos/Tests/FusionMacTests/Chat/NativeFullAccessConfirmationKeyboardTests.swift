import AppKit
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor final class NativeFullAccessConfirmationKeyboardTests: XCTestCase {
    func testCancelIsWindowDefaultButton() async throws {
        let fixture = try await makeFixture()
        defer { fixture.window.orderOut(nil); fixture.window.close() }
        let cancel = try XCTUnwrap(allButtons(in: fixture.window.contentView).first {
            $0.title == "Cancel" && $0.accessibilityIdentifier() == "chat.fullAccessConfirm.cancel"
        })
        XCTAssertEqual(cancel.keyEquivalent, "\r")
        XCTAssertTrue(fixture.window.defaultButtonCell === cancel.cell)
        XCTAssertTrue((fixture.window.accessibilityDefaultButton() as? NSButton) === cancel)
    }

    func testReturnCancelsWithoutEnablingFullAccess() async throws {
        let fixture = try await makeFixture()
        defer { fixture.window.orderOut(nil); fixture.window.close() }
        let event = try key(in: fixture.window, characters: "\r", keyCode: 36)
        XCTAssertTrue(fixture.window.performKeyEquivalent(with: event))
        XCTAssertEqual(fixture.actions.cancelCount, 1)
        XCTAssertEqual(fixture.actions.confirmCount, 0)
    }

    func testEscapeCancelsWithoutEnablingFullAccess() async throws {
        let fixture = try await makeFixture()
        defer { fixture.window.orderOut(nil); fixture.window.close() }
        let event = try key(in: fixture.window, characters: "\u{1b}", keyCode: 53)
        XCTAssertTrue(fixture.window.performKeyEquivalent(with: event))
        XCTAssertEqual(fixture.actions.cancelCount, 1)
        XCTAssertEqual(fixture.actions.confirmCount, 0)
    }

    private func makeFixture() async throws -> (window: NSWindow, actions: ConfirmationActions) {
        _ = NSApplication.shared
        let actions = ConfirmationActions()
        let view = NativeFullAccessConfirmationView(
            onCancel: { actions.cancelCount += 1 },
            onConfirm: { actions.confirmCount += 1 }
        )
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 300),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(50))
        host.layoutSubtreeIfNeeded()
        _ = window.accessibilityChildren()
        return (window, actions)
    }

    private func key(in window: NSWindow, characters: String, keyCode: UInt16) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: characters, charactersIgnoringModifiers: characters,
            isARepeat: false, keyCode: keyCode))
    }

    private func allButtons(in view: NSView?) -> [NSButton] {
        guard let view else { return [] }
        var buttons = (view as? NSButton).map { [$0] } ?? []
        buttons.append(contentsOf: view.subviews.flatMap { allButtons(in: $0) })
        return buttons
    }
}

@MainActor private final class ConfirmationActions {
    var cancelCount = 0
    var confirmCount = 0
}
