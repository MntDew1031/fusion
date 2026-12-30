import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeInterruptedCommandOutputTests: XCTestCase {
    func testInterruptedOutputCardUsesExactTerminalItemAndExistingProjectChecks() throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/FusionMac/Views/ChatPaneView.swift")
        let text = try String(contentsOf: source, encoding: .utf8)
        let start = try XCTUnwrap(text.range(of: "private func transcriptItemView("))
        let end = try XCTUnwrap(text.range(of: "private func compactionMarker(", range: start.upperBound..<text.endIndex))
        let row = text[start.lowerBound..<end.lowerBound]
        XCTAssertTrue(row.contains("item.id == .execution(executionID)"))
        XCTAssertTrue(text.contains("chat.interruptedCommandOutputExecutionID("))
        XCTAssertTrue(row.contains("workspace.chatProjectMatchesSelection(paneID: paneID)"))
        XCTAssertTrue(row.contains("access.hasCommandOutput(for: workspace.projects?.selection)"))
    }

}
