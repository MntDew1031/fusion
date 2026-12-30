import Foundation
import XCTest

/// Source wiring checks are windowless. The hosted Git and command receipts
/// exercise the actual status read and supervised process lifecycle separately.
final class NativeGitCommandRefreshWiringTests: XCTestCase {
    func testCompletedCommandInvalidatesGitForItsPhysicalProjectRoot() throws {
        let access = try source("Stores/WorkspaceAgentAccess.swift")
        let command = try XCTUnwrap(access.range(of: "private func performCommand("))
        let next = try XCTUnwrap(access.range(of: "private struct CommandPresentation:",
                                              range: command.upperBound..<access.endIndex))
        let body = access[command.lowerBound..<next.lowerBound]
        XCTAssertTrue(body.contains("mutationDidSettle(selected.rootIdentity)"),
            "A command can change files with empty output or a failed exit; its settled process must invalidate Git.")
    }

    func testGitReadFollowsOnlyItsOwnWindowReturningToFront() throws {
        let pane = try source("Views/Projects/LocalProjectPaneView.swift")
        let store = try source("Stores/WorkspaceStore.swift")
        XCTAssertTrue(pane.contains("NSWindow.didBecomeKeyNotification"))
        XCTAssertTrue(pane.contains("refreshGitChangesForForegroundWindow"))
        XCTAssertTrue(store.contains("func refreshGitChangesForForegroundWindow("))
        XCTAssertTrue(store.contains("attachment.currentWindow() === window"),
            "A sibling window's key notification must not mint this project's Git read.")
    }

    func testCommandCardCanNameTheCommandAndVerifiedChangesWithEmptyStdout() throws {
        let pane = try source("Views/ChatPaneView.swift")
        let card = try XCTUnwrap(pane.range(of: "struct ChatCommandOutputCard: View"))
        let next = try XCTUnwrap(pane.range(of: "struct ChatAssistantExecutionMetadataView:",
                                           range: card.upperBound..<pane.endIndex))
        let body = pane[card.lowerBound..<next.lowerBound]
        XCTAssertTrue(body.contains("verifiedChangeSummary"))
        XCTAssertTrue(body.contains("command: String?"))
        XCTAssertTrue(body.contains("No command output was captured."),
            "Keep the stdout evidence available even when the command summary is shown.")
    }

    func testSameProjectChatSelectionRefreshesVisibleGitWithoutNewAuthority() throws {
        let store = try source("Stores/WorkspaceStore.swift")
        let selection = try XCTUnwrap(store.range(of: "private func chatSelectionDidChange(paneID: UUID)"))
        let next = try XCTUnwrap(store.range(of: "private func", range: selection.upperBound..<store.endIndex))
        let body = store[selection.lowerBound..<next.lowerBound]
        XCTAssertTrue(body.contains("refreshGitAfterSameProjectChatSelection(paneID: paneID)"))
        XCTAssertTrue(store.contains("associatedProject(for: paneID)?.key == selectedChatProject?.key"))
        XCTAssertTrue(store.contains("refreshVisibleGitChanges(paneID: gitPaneID)"))
    }

    func testEmptyRecoveryKeepsRefusalReasonAndOffersSafeReadback() throws {
        let sheet = try source("Views/Git/NativeGitRecoverySheet.swift")
        let view = try source("Views/Git/NativeGitRecoveryView.swift")
        XCTAssertTrue(sheet.contains("outcome.diagnostic"))
        XCTAssertTrue(sheet.contains("retryStageSelection()"))
        XCTAssertTrue(sheet.contains("workspace.mutateGitIndex(paneID: paneID, selection: retry)"))
        XCTAssertTrue(view.contains("refusedActionMessage"))
        XCTAssertTrue(view.contains("Read Git Changes Again"))
        XCTAssertTrue(view.contains("Try Stage Again"))
    }

    func testNarrowGitListGetsMoreHeightThanPreviewMinimum() throws {
        let view = try source("Views/Git/NativeGitChangesView.swift")
        XCTAssertTrue(view.contains("status(changes).frame(minHeight: 220, idealHeight: 360)"))
        XCTAssertTrue(view.contains("previewView(session).frame(minHeight: 100"))
    }

    private func source(_ path: String) throws -> String {
        let macOS = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: macOS.appendingPathComponent("Sources/FusionMac/\(path)"), encoding: .utf8)
    }
}
