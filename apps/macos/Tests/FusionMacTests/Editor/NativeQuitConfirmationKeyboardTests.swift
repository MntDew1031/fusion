import AppKit
import XCTest
@testable import FusionMac

@MainActor
final class NativeQuitConfirmationKeyboardTests: XCTestCase {
    func testQuitOffersSaveDontSaveAndCancel() {
        XCTAssertEqual(Set(NativeApplicationDelegate.makeQuitConfirmationAlert().buttons.map(\.title)), Set(["Save", "Keep", "Discard", "Cancel"]))
    }

    func testCancelIsDefaultAndShortcutIsDiscoverable() throws {
        let alert = NativeApplicationDelegate.makeQuitConfirmationAlert()
        alert.layout()
        let buttons = alert.buttons
        XCTAssertEqual(buttons.map(\.title), ["Cancel", "Discard", "Save", "Keep"])
        let cancel = try XCTUnwrap(buttons.first)
        let affirmative = buttons[1]
        let instruction = "Press Return to cancel, Command-S to save, or Command-Option-Q to quit without saving editor changes."
        XCTAssertEqual(alert.messageText, "Save changes before quitting Fusion?")
        XCTAssertTrue(alert.informativeText.hasPrefix("This stops open terminal sessions and their attached jobs and closes all Fusion windows."))
        XCTAssertTrue(alert.informativeText.hasSuffix(instruction))
        XCTAssertTrue(affirmative.accessibilityHelp()?.contains("Command-Option-Q") == true)
        XCTAssertEqual(cancel.keyEquivalent, "\r")
        XCTAssertEqual(cancel.keyEquivalentModifierMask, [])
        XCTAssertTrue(alert.window.defaultButtonCell === (cancel.cell as? NSButtonCell))
        XCTAssertEqual(affirmative.keyEquivalent, "q")
        XCTAssertEqual(affirmative.keyEquivalentModifierMask, [.command, .option])
        XCTAssertNotEqual(affirmative.keyEquivalent, "\r")
    }

    func testCommandSSavesWithoutApprovingDiscard() throws {
        let (alert, cancel, discard) = makeAlertWithActionSpies()
        let save = ButtonActionSpy()
        alert.buttons[2].target = save
        alert.buttons[2].action = #selector(ButtonActionSpy.press(_:))
        XCTAssertTrue(alert.buttons[2].accessibilityHelp()?.contains("Command-S") == true)
        XCTAssertTrue(alert.window.performKeyEquivalent(with: try key(in: alert.window, modifiers: [.command], characters: "s", ignoringModifiers: "s", keyCode: 1)))
        XCTAssertEqual(save.count, 1)
        XCTAssertEqual(cancel.count, 0)
        XCTAssertEqual(discard.count, 0)
    }

    func testAlertWindowRoutesChordToAffirmativeAndPlainReturnToCancel() throws {
        let (alert, cancelSpy, affirmativeSpy) = makeAlertWithActionSpies()
        let window = alert.window
        let chord = try key(in: window, modifiers: [.command, .option], characters: "œ",
                            ignoringModifiers: "q", keyCode: 12)
        XCTAssertNotEqual(chord.characters, chord.charactersIgnoringModifiers)
        XCTAssertTrue(window.performKeyEquivalent(with: chord))
        XCTAssertEqual(affirmativeSpy.count, 1)
        XCTAssertEqual(cancelSpy.count, 0)

        let plainReturn = try key(in: window, characters: "\r", ignoringModifiers: "\r", keyCode: 36)
        XCTAssertTrue(window.performKeyEquivalent(with: plainReturn))
        XCTAssertEqual(cancelSpy.count, 1)
        XCTAssertEqual(affirmativeSpy.count, 1)
    }

    func testOtherKeysRepeatQuitAndDisabledAffirmativeCannotApprove() throws {
        let (alert, cancelSpy, affirmativeSpy) = makeAlertWithActionSpies()
        let window = alert.window
        let otherKeys: [(NSEvent.ModifierFlags, String, String, UInt16)] = [
            ([], "q", "q", 12),
            ([.option], "œ", "q", 12),
            ([.command], "q", "q", 12),
            ([.command], "q", "q", 12), // Repeated ordinary Quit while the dialog is open.
            ([.command], "\r", "\r", 36),
        ]
        for (modifiers, characters, ignoring, code) in otherKeys {
            _ = window.performKeyEquivalent(with: try key(in: window, modifiers: modifiers,
                                                           characters: characters, ignoringModifiers: ignoring,
                                                           keyCode: code))
            XCTAssertEqual(affirmativeSpy.count, 0)
        }
        XCTAssertEqual(cancelSpy.count, 0)

        alert.buttons[1].isEnabled = false
        _ = window.performKeyEquivalent(with: try key(in: window, modifiers: [.command, .option],
                                                       characters: "œ", ignoringModifiers: "q", keyCode: 12))
        XCTAssertEqual(affirmativeSpy.count, 0)
        XCTAssertEqual(cancelSpy.count, 0)
    }

    private func makeAlertWithActionSpies() -> (NSAlert, ButtonActionSpy, ButtonActionSpy) {
        let alert = NativeApplicationDelegate.makeQuitConfirmationAlert()
        alert.layout()
        let cancel = ButtonActionSpy(), affirmative = ButtonActionSpy()
        alert.buttons[0].target = cancel
        alert.buttons[0].action = #selector(ButtonActionSpy.press(_:))
        alert.buttons[1].target = affirmative
        alert.buttons[1].action = #selector(ButtonActionSpy.press(_:))
        return (alert, cancel, affirmative)
    }

    private func key(in window: NSWindow, modifiers: NSEvent.ModifierFlags = [], characters: String,
                     ignoringModifiers: String, keyCode: UInt16) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                      timestamp: ProcessInfo.processInfo.systemUptime,
                                      windowNumber: window.windowNumber, context: nil,
                                      characters: characters, charactersIgnoringModifiers: ignoringModifiers,
                                      isARepeat: false, keyCode: keyCode))
    }
}

@MainActor
private final class ButtonActionSpy: NSObject {
    private(set) var count = 0
    @objc func press(_ sender: NSButton) { count += 1 }
}
