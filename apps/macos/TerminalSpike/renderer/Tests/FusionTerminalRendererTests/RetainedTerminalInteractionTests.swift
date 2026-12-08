import AppKit
import SwiftTerm
import XCTest
@testable import FusionTerminalRenderer

final class RetainedTerminalInteractionTests: XCTestCase {
    @MainActor
    func testTerminalCommandsAndControlInputRemainRaw() throws {
        var sent: [Data] = []
        let owner = RetainedTerminalRenderer(input: { _, bytes in sent.append(bytes) }, size: { _, _, _ in })
        defer { _ = owner.dispose() }
        let view = owner.terminalView

        for (selector, expected) in [
            ("moveUp:", "\u{1b}[A"), ("moveDown:", "\u{1b}[B"),
            ("moveLeft:", "\u{1b}[D"), ("moveRight:", "\u{1b}[C"),
            ("moveToBeginningOfLine:", "\u{1b}[H"), ("moveToEndOfLine:", "\u{1b}[F"),
            ("insertTab:", "\t"), ("cancelOperation:", "\u{1b}")
        ] {
            view.doCommand(by: Selector((selector)))
            XCTAssertEqual(sent.popLast(), Data(expected.utf8), selector)
        }
        view.insertText("i", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(sent.popLast(), Data("i".utf8), "Vim receives text as raw PTY bytes")

        let controlC = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: .control, timestamp: 0, windowNumber: 0, context: nil,
            characters: "c", charactersIgnoringModifiers: "c", isARepeat: false, keyCode: 8))
        view.keyDown(with: controlC)
        XCTAssertEqual(sent.popLast(), Data([3]))
        XCTAssertTrue(sent.isEmpty)
    }

    @MainActor
    func testOptionArrowsSendWordNavigationWithoutChangingOptionTextPolicy() throws {
        var sent: [Data] = []
        let owner = RetainedTerminalRenderer(input: { _, bytes in sent.append(bytes) }, size: { _, _, _ in })
        defer { _ = owner.dispose() }
        XCTAssertFalse(owner.terminalView.optionAsMetaKey)

        for (keyCode, key, expected) in [
            (UInt16(123), NSLeftArrowFunctionKey, "\u{1b}b"),
            (UInt16(124), NSRightArrowFunctionKey, "\u{1b}f")
        ] {
            let character = String(UnicodeScalar(key)!)
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: .option, timestamp: 0, windowNumber: 0, context: nil,
                characters: character, charactersIgnoringModifiers: character,
                isARepeat: false, keyCode: keyCode))
            owner.terminalView.keyDown(with: event)
            XCTAssertEqual(sent.popLast(), Data(expected.utf8))
        }
        XCTAssertTrue(sent.isEmpty)
    }

    @MainActor
    func testBracketedMultilinePasteIsOneAdmittedInput() throws {
        var sent: [Data] = []
        let owner = RetainedTerminalRenderer(input: { _, bytes in sent.append(bytes) }, size: { _, _, _ in })
        let board = NSPasteboard.withUniqueName()
        defer { _ = owner.dispose(); board.releaseGlobally() }
        try owner.feed(Data("\u{1b}[?2004h".utf8), identity: owner.identity, sequence: 0)
        let text = "first line\r\nsecond line"
        board.setString(text, forType: .string)

        owner.terminalView.performPaste(from: board)

        XCTAssertEqual(sent, [Data("\u{1b}[200~\(text)\u{1b}[201~".utf8)],
                       "A partial admission must never send only one paste delimiter")
    }

    @MainActor
    func testUnsafePastesAreRefusedWithoutInputAndExplainWhy() throws {
        var sent: [Data] = []
        var reasons: [String] = []
        let owner = RetainedTerminalRenderer(input: { _, bytes in sent.append(bytes) },
            size: { _, _, _ in }, pasteRejected: { reasons.append($0) })
        let board = NSPasteboard.withUniqueName()
        defer { _ = owner.dispose(); board.releaseGlobally() }

        board.setString("first\nsecond", forType: .string)
        owner.terminalView.performPaste(from: board)
        XCTAssertTrue(sent.isEmpty)
        XCTAssertEqual(reasons.count, 1)
        XCTAssertTrue(reasons[0].contains("bracketed paste"))

        board.setString("first\r\nsecond", forType: .string)
        owner.terminalView.performPaste(from: board)
        XCTAssertTrue(sent.isEmpty, "CRLF is a newline even when Swift treats it as one grapheme")
        XCTAssertEqual(reasons.count, 2)

        try owner.feed(Data("\u{1b}[?2004h".utf8), identity: owner.identity, sequence: 0)
        board.setString("first\u{1b}[201~\nsecond", forType: .string)
        owner.terminalView.performPaste(from: board)
        XCTAssertTrue(sent.isEmpty, "An embedded closing delimiter must never escape bracketed paste")
        XCTAssertEqual(reasons.count, 3)
        XCTAssertTrue(reasons[2].contains("control characters"))

        board.setString(String(repeating: "x", count: 65_536), forType: .string)
        owner.terminalView.performPaste(from: board)
        XCTAssertTrue(sent.isEmpty)
        XCTAssertEqual(reasons.count, 4)
        XCTAssertTrue(reasons[3].contains("64 KiB"))
    }

    @MainActor
    func testCopySelectionUsesOnlySelectedScrollback() throws {
        var sent: [Data] = []
        let owner = RetainedTerminalRenderer(input: { _, bytes in sent.append(bytes) }, size: { _, _, _ in })
        let board = NSPasteboard.withUniqueName()
        defer { _ = owner.dispose(); board.releaseGlobally() }
        try owner.feed(Data("COPY_SELECTED".utf8), identity: owner.identity, sequence: 0)
        owner.terminalView.selectAll()
        XCTAssertTrue(owner.setInputEnabled(false), "Stopped scrollback remains copyable")

        owner.terminalView.performCopy(to: board)

        XCTAssertTrue(board.string(forType: .string)?.contains("COPY_SELECTED") == true)
        XCTAssertTrue(sent.isEmpty, "Copy never sends terminal input")
    }

    @MainActor
    func testNativeCopyPasteOfSelectedMultilineOutputUsesOnlyPrivatePasteboard() throws {
        var sent: [Data] = []
        let owner = RetainedTerminalRenderer(input: { _, bytes in sent.append(bytes) }, size: { _, _, _ in })
        defer { _ = owner.dispose() }
        let view = owner.terminalView
        try owner.feed(Data("ALPHA\r\nBRAVO".utf8), identity: owner.identity, sequence: 0)
        try owner.feed(Data("\u{1b}[?2004h".utf8), identity: owner.identity, sequence: 1)
        view.selection.setSelection(start: Position(col: 0, row: 0), end: Position(col: 5, row: 1))
        XCTAssertEqual(view.getSelection(), "ALPHA\nBRAVO")
        let generalChangeCount = NSPasteboard.general.changeCount

        view.copy(view)
        XCTAssertTrue(sent.isEmpty)
        view.paste(view)

        XCTAssertEqual(sent, [Data("\u{1b}[200~ALPHA\nBRAVO\u{1b}[201~".utf8)])
        XCTAssertEqual(NSPasteboard.general.changeCount, generalChangeCount)
    }

    @MainActor
    func testCommandCopyPastePreservesSelectionAndUsesPrivatePasteboard() throws {
        var sent: [Data] = []
        let owner = RetainedTerminalRenderer(input: { _, bytes in sent.append(bytes) }, size: { _, _, _ in })
        defer { _ = owner.dispose() }
        let view = owner.terminalView
        try owner.feed(Data("one\r\ntwo".utf8), identity: owner.identity, sequence: 0)
        try owner.feed(Data("\u{1b}[?2004h".utf8), identity: owner.identity, sequence: 1)
        view.selection.setSelection(start: Position(col: 0, row: 0), end: Position(col: 3, row: 1))
        let generalChangeCount = NSPasteboard.general.changeCount

        for (character, keyCode) in [("c", UInt16(8)), ("v", UInt16(9))] {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil,
                characters: character, charactersIgnoringModifiers: character,
                isARepeat: false, keyCode: keyCode))
            view.keyDown(with: event)
        }

        XCTAssertEqual(sent, [Data("\u{1b}[200~one\ntwo\u{1b}[201~".utf8)])
        XCTAssertEqual(NSPasteboard.general.changeCount, generalChangeCount)
    }

    @MainActor
    func testScrollbackEvictsOldLinesAndAnchorsViewportUntilItsLineIsEvicted() throws {
        let owner = RetainedTerminalRenderer(input: { _, _ in }, size: { _, _, _ in })
        defer { _ = owner.dispose() }
        let view = owner.terminalView
        let terminal = view.getTerminal()
        var sequence: UInt64 = 0
        func feed(_ text: String) throws {
            try owner.feed(Data(text.utf8), identity: owner.identity, sequence: sequence)
            sequence += 1
        }
        func topLine() -> String {
            terminal.getLine(row: 0)?.translateToString(trimRight: true,
                skipNullCellsFollowingWide: true, characterProvider: { terminal.getCharacter(for: $0) }) ?? ""
        }

        let capacity = terminal.rows + 1_000
        let flooded = capacity + 32
        try feed((0..<flooded).map { "row-\($0)\r\n" }.joined())
        XCTAssertNil(terminal.getScrollInvariantLine(row: 0), "Oldest scrollback is no longer retained")
        XCTAssertNil(terminal.getScrollInvariantLine(row: flooded - capacity - 1),
                     "The ring retains at most scrollback plus the actual viewport rows")
        XCTAssertNotNil(terminal.getScrollInvariantLine(row: flooded - 1))
        XCTAssertFalse(topLine().contains("row-0"), "Oldest output must be evicted")

        view.scrollUp(lines: 10)
        let anchored = topLine()
        XCTAssertTrue(anchored.hasPrefix("row-"))
        for i in flooded..<(flooded + 5) { try feed("row-\(i)\r\n") }
        XCTAssertEqual(topLine(), anchored, "Streaming output must not move a scrolled-up viewport")
        view.scrollTo(row: 0)
        let oldest = topLine()
        for i in (flooded + 5)..<(flooded + 10) { try feed("row-\(i)\r\n") }
        XCTAssertNotEqual(topLine(), oldest, "Eviction may advance a viewport pinned at the oldest line")
        XCTAssertNil(terminal.getScrollInvariantLine(row: flooded + 10 - capacity - 1),
                     "Repeated eviction keeps the bound")
    }

    @MainActor
    func testEmbeddedUnicodeSideTableHasEntryAndClusterLimits() throws {
        let owner = RetainedTerminalRenderer(input: { _, _ in }, size: { _, _, _ in })
        defer { _ = owner.dispose() }
        owner.layout(width: 4_000, height: 2_400)
        let cellStride = MemoryLayout<CharData>.stride
        let cellCeiling = (owner.rows + 1_000) * owner.columns * cellStride
        print("Fusion terminal base cell ceiling: \(owner.columns)x\(owner.rows), stride \(cellStride), \(cellCeiling) bytes")
        XCTAssertLessThanOrEqual(owner.columns, 1_000)
        XCTAssertLessThanOrEqual(owner.rows, 1_000)
        let terminal = owner.terminalView.getTerminal()
        let clusters = (0..<4_096).map { index in
            String(UnicodeScalar(0xE000 + index)!) + "\u{301}\r\n"
        }.joined()
        try owner.feed(Data(clusters.utf8), identity: owner.identity, sequence: 0)
        try owner.feed(Data("q\u{301}".utf8), identity: owner.identity, sequence: 1)
        let last = terminal.getLine(row: terminal.rows - 1)?.translateToString(trimRight: true,
            skipNullCellsFollowingWide: true, characterProvider: { terminal.getCharacter(for: $0) })
        XCTAssertEqual(last, "\u{fffd}", "New clusters fall back after the bounded side table fills")

        let long = RetainedTerminalRenderer(input: { _, _ in }, size: { _, _, _ in })
        defer { _ = long.dispose() }
        let longTerminal = long.terminalView.getTerminal()
        try long.feed(Data(("a" + String(repeating: "\u{301}", count: 64)).utf8),
                      identity: long.identity, sequence: 0)
        let longLine = longTerminal.getLine(row: 0)?.translateToString(trimRight: true,
            skipNullCellsFollowingWide: true, characterProvider: { longTerminal.getCharacter(for: $0) }) ?? ""
        XCTAssertLessThanOrEqual(longLine.utf8.count, 128,
                                 "One visually narrow grapheme must not retain unbounded bytes")
    }
}
