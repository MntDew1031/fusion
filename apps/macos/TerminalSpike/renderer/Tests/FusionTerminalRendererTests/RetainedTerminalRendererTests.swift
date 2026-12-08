import AppKit
import XCTest
@testable import FusionTerminalRenderer

final class RetainedTerminalRendererTests: XCTestCase {
    @MainActor func testRetainedViewHiddenOutputAndGenerationAdmission() throws {
        var inputs: [Data] = []
        let owner = RetainedTerminalRenderer(input: { _, bytes in inputs.append(bytes) }, size: { _, _, _ in })
        let view = owner.hostView
        try owner.feed(Data("hello".utf8), identity: owner.identity, sequence: 0)
        XCTAssertTrue(owner.setVisible(false))
        try owner.feed(Data(" world\u{1b}[6n".utf8), identity: owner.identity, sequence: 1)
        XCTAssertFalse(inputs.isEmpty, "Hidden terminal must still answer protocol queries")
        let count = inputs.count
        owner.terminalView.insertText("ignored", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(inputs.count, count)
        XCTAssertThrowsError(try owner.feed(Data("bad".utf8), identity: .init(), sequence: 2))
        XCTAssertThrowsError(try owner.feed(Data("bad".utf8), identity: owner.identity, sequence: 0))
        XCTAssertTrue(owner.setVisible(true)); XCTAssertTrue(owner.hostView === view)
        XCTAssertTrue(line(owner).hasPrefix("hello world"))
        owner.terminalView.insertText("okay", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(inputs.last, Data("okay".utf8))
        XCTAssertTrue(owner.dispose())
        XCTAssertThrowsError(try owner.feed(Data(), identity: owner.identity, sequence: 2))
        owner.send(source: owner.terminalView, data: Array("late".utf8)[...])
        XCTAssertEqual(inputs.last, Data("okay".utf8))
    }
    @MainActor func testFragmentedUnicodeANSIAndResetKeepPolicy() throws {
        let owner = RetainedTerminalRenderer(input: { _, _ in }, size: { _, _, _ in })
        let text = "\u{1b}[32mcafé🌱\u{1b}[0m"
        for (sequence, byte) in text.utf8.enumerated() {
            try owner.feed(Data([byte]), identity: owner.identity, sequence: UInt64(sequence))
        }
        XCTAssertTrue(line(owner).contains("café🌱"))
        // OSC52 cannot use the AppKit clipboard delegate before or after RIS.
        let poison = "\u{1b}c\u{1b}]52;c;aGVsbG8=\u{7}\u{1b}_Gf=100,t=d;AAAA\u{1b}\\AFTER"
        try owner.feed(Data(poison.utf8), identity: owner.identity, sequence: UInt64(text.utf8.count))
        XCTAssertTrue(line(owner).hasPrefix("AFTER"))
        XCTAssertTrue(owner.dispose())
    }
    @MainActor func testResizeCoalescesAndRetainsGeometryWhenHidden() throws {
        var sizes: [(Int, Int)] = []
        let owner = RetainedTerminalRenderer(input: { _, _ in }, size: { _, c, r in sizes.append((c, r)) })
        owner.layout(width: 640, height: 360)
        XCTAssertFalse(sizes.isEmpty)
        let size = (owner.columns, owner.rows), count = sizes.count
        owner.layout(width: 640, height: 360)
        XCTAssertEqual(sizes.count, count)
        XCTAssertTrue(owner.setVisible(false))
        owner.layout(width: 0, height: 0); owner.layout(width: 1000, height: 800)
        XCTAssertEqual(owner.columns, size.0); XCTAssertEqual(owner.rows, size.1)
        XCTAssertTrue(owner.setVisible(true))
        owner.layout(width: .infinity, height: 50)
        XCTAssertEqual(sizes.count, count)
        XCTAssertTrue(owner.dispose())
    }
    @MainActor func testMarkedTextPreventsHideAndDisposeUntilCommitted() {
        var inputs: [Data] = []
        let owner = RetainedTerminalRenderer(input: { _, data in inputs.append(data) }, size: { _, _, _ in })
        let range = NSRange(location: NSNotFound, length: 0)
        owner.terminalView.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: range)
        XCTAssertTrue(owner.terminalView.hasMarkedText())
        XCTAssertFalse(owner.setVisible(false)); XCTAssertFalse(owner.dispose())
        XCTAssertTrue(inputs.isEmpty)
        owner.terminalView.insertText("日本", replacementRange: range)
        XCTAssertFalse(owner.terminalView.hasMarkedText())
        XCTAssertEqual(inputs.last, Data("日本".utf8))
        XCTAssertTrue(owner.setVisible(false)); XCTAssertTrue(owner.dispose())
    }
    @MainActor func testOutputBoundsRejectBeforeConsumingSequence() throws {
        let owner = RetainedTerminalRenderer(input: { _, _ in }, size: { _, _, _ in })
        XCTAssertThrowsError(try owner.feed(Data(repeating: 65, count: 65537), identity: owner.identity, sequence: 0))
        try owner.feed(Data("ok".utf8), identity: owner.identity, sequence: 0)
        XCTAssertTrue(line(owner).hasPrefix("ok"))
        XCTAssertTrue(owner.dispose())
    }
    @MainActor func testAccessibilityReadsOnlyTheBoundedActiveViewportWithoutSendingInput() throws {
        var inputs: [Data] = []
        let owner = RetainedTerminalRenderer(input: { _, data in inputs.append(data) }, size: { _, _, _ in })
        owner.setAccessibilityAdmission { true }
        let terminal = owner.terminalView.getTerminal()
        terminal.resize(cols: 512, rows: RetainedTerminalRenderer.maximumAccessibilityLines + 8)
        let history = "OUTSIDE_ACCESSIBILITY_VIEWPORT\r\n" +
            String(repeating: "history\r\n", count: terminal.rows + 7) + "history"
        try owner.feed(Data(history.utf8), identity: owner.identity, sequence: 0)
        let historyValue = try XCTUnwrap(owner.hostView.accessibilityValue() as? String)
        XCTAssertFalse(historyValue.contains("OUTSIDE_ACCESSIBILITY_VIEWPORT"))
        XCTAssertEqual(historyValue.split(separator: "\n", omittingEmptySubsequences: false).count,
                       RetainedTerminalRenderer.maximumAccessibilityLines)

        let wide = String(repeating: "x", count: terminal.cols - 1) + "\r\n"
        try owner.feed(Data(String(repeating: wide, count: terminal.rows).utf8.prefix(65_536)),
                       identity: owner.identity, sequence: 1)

        let value = try XCTUnwrap(owner.hostView.accessibilityValue() as? String)
        XCTAssertLessThanOrEqual(value.split(separator: "\n", omittingEmptySubsequences: false).count,
                                 RetainedTerminalRenderer.maximumAccessibilityLines)
        XCTAssertLessThanOrEqual(value.unicodeScalars.count,
                                 RetainedTerminalRenderer.maximumAccessibilityCharacters)
        XCTAssertTrue(inputs.isEmpty, "Accessibility reads must never send terminal input")

        let clustered = RetainedTerminalRenderer(input: { _, data in inputs.append(data) }, size: { _, _, _ in })
        clustered.setAccessibilityAdmission { true }
        let hostileCluster = "a" + String(repeating: "\u{301}",
            count: RetainedTerminalRenderer.maximumAccessibilityCharacters + 1_024)
        try clustered.feed(Data(hostileCluster.utf8), identity: clustered.identity, sequence: 0)
        let clusteredValue = try XCTUnwrap(clustered.hostView.accessibilityValue() as? String)
        XCTAssertGreaterThan(hostileCluster.unicodeScalars.count,
                             RetainedTerminalRenderer.maximumAccessibilityCharacters)
        XCTAssertLessThanOrEqual(clusteredValue.unicodeScalars.count,
                                 RetainedTerminalRenderer.maximumAccessibilityCharacters)
        XCTAssertTrue(inputs.isEmpty)
    }
    @MainActor func testAccessibilityRejectsStaleHiddenDisposedAndCrossSessionReads() throws {
        var inputs = 0
        let first = RetainedTerminalRenderer(input: { _, _ in inputs += 1 }, size: { _, _, _ in })
        let second = RetainedTerminalRenderer(input: { _, _ in inputs += 1 }, size: { _, _, _ in })
        first.setAccessibilityAdmission { true }; second.setAccessibilityAdmission { true }
        try first.feed(Data("FIRST_PRIVATE_SESSION".utf8), identity: first.identity, sequence: 0)
        try second.feed(Data("SECOND_VISIBLE_SESSION".utf8), identity: second.identity, sequence: 0)

        XCTAssertNil(second.accessibilityViewportText(identity: first.identity))
        let secondValue = try XCTUnwrap(second.hostView.accessibilityValue() as? String)
        XCTAssertTrue(secondValue.contains("SECOND_VISIBLE_SESSION"))
        XCTAssertFalse(secondValue.contains("FIRST_PRIVATE_SESSION"))
        XCTAssertTrue(first.setVisible(false)); XCTAssertNil(first.hostView.accessibilityValue())
        XCTAssertTrue(first.setVisible(true)); first.setAccessibilityAdmission { false }
        XCTAssertNil(first.hostView.accessibilityValue())
        XCTAssertTrue(first.dispose()); XCTAssertNil(first.hostView.accessibilityValue())
        XCTAssertEqual(inputs, 0)
    }
    @MainActor private func line(_ owner: RetainedTerminalRenderer) -> String {
        let terminal = owner.terminalView.getTerminal()
        return terminal.getLine(row: 0)?.translateToString(trimRight: true, skipNullCellsFollowingWide: true, characterProvider: { terminal.getCharacter(for: $0) }) ?? ""
    }
}
