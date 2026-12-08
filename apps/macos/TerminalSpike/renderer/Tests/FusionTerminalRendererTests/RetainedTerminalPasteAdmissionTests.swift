import AppKit
import XCTest
@testable import FusionTerminalRenderer

/// Paste admission only. Copy, bracketed paste, selection
/// and pasteboard handling are covered by interaction tests; these cases
/// show that a refused paste performs none of its early side effects, and that
/// an admitted paste still reaches the sending path. All fixtures use named
/// pasteboards so the user's clipboard is never read or modified.
final class RetainedTerminalPasteAdmissionTests: XCTestCase {
    private static let fixture = "fusion-paste-admission-fixture-4F21"

    @MainActor
    private func renderer(inputs: @escaping (Data) -> Void = { _ in },
                          admits: @escaping () -> Bool) -> RetainedTerminalRenderer {
        let owner = RetainedTerminalRenderer(input: { _, bytes in inputs(bytes) }, size: { _, _, _ in })
        owner.setInteractionCallbacks(admitUserInput: admits, didFocus: {})
        return owner
    }
    private func pasteboard() -> NSPasteboard {
        let board = NSPasteboard.withUniqueName()
        board.setString(Self.fixture, forType: .string)
        return board
    }
    private func sent(_ inputs: [Data]) -> String {
        String(decoding: inputs.reduce(Data(), +), as: UTF8.self)
    }

    /// The exact early-side-effect regression: the inherited three-argument
    /// insertText clears composition before any send admission check.
    @MainActor
    func testPasteRefusedAfterAdmissionChangePreservesMarkedTextAndSendsNothing() {
        var admitted = true
        var inputs: [Data] = []
        let owner = renderer(inputs: { inputs.append($0) }, admits: { admitted })
        let board = pasteboard()
        defer { _ = owner.dispose(); board.releaseGlobally() }

        owner.terminalView.setMarkedText("漢", selectedRange: NSRange(location: 0, length: 1),
                                         replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(owner.hasMarkedText, "Composition must start while input is admitted")
        let before = inputs.count

        admitted = false
        owner.terminalView.performPaste(from: board)

        XCTAssertTrue(owner.hasMarkedText, "A refused paste must not destroy composition")
        XCTAssertEqual(inputs.count, before)
        XCTAssertFalse(sent(inputs).contains(Self.fixture))
    }

    @MainActor
    func testHiddenInputDisabledAndDisposedRenderersRefusePaste() {
        let board = pasteboard()
        defer { board.releaseGlobally() }

        var hiddenInputs: [Data] = []
        let hidden = renderer(inputs: { hiddenInputs.append($0) }, admits: { true })
        XCTAssertTrue(hidden.setVisible(false))
        hidden.terminalView.performPaste(from: board)
        XCTAssertTrue(hiddenInputs.isEmpty)
        XCTAssertTrue(hidden.dispose())

        var disabledInputs: [Data] = []
        let disabled = renderer(inputs: { disabledInputs.append($0) }, admits: { true })
        XCTAssertTrue(disabled.setInputEnabled(false))
        disabled.terminalView.performPaste(from: board)
        XCTAssertTrue(disabledInputs.isEmpty)
        XCTAssertTrue(disabled.dispose())

        var disposedInputs: [Data] = []
        let disposed = renderer(inputs: { disposedInputs.append($0) }, admits: { true })
        XCTAssertTrue(disposed.dispose())
        disposed.terminalView.performPaste(from: board)
        XCTAssertTrue(disposedInputs.isEmpty)

        // A workspace that refuses interaction is refused for the same reason.
        var refusedInputs: [Data] = []
        let refused = renderer(inputs: { refusedInputs.append($0) }, admits: { false })
        defer { _ = refused.dispose() }
        refused.terminalView.performPaste(from: board)
        XCTAssertTrue(refusedInputs.isEmpty)
    }

    @MainActor
    func testAdmittedPasteStillUsesTheInheritedPasteboardPath() {
        var inputs: [Data] = []
        let owner = renderer(inputs: { inputs.append($0) }, admits: { true })
        let board = pasteboard()
        defer { _ = owner.dispose(); board.releaseGlobally() }

        owner.terminalView.performPaste(from: board)
        XCTAssertTrue(sent(inputs).contains(Self.fixture), "Admitted paste must retain inherited behavior")
        XCTAssertFalse(owner.hasMarkedText)
    }
}
