import FusionCore
import XCTest
@testable import FusionMac

final class ConversationSummaryPresentationTests: XCTestCase {
    func testSummaryUsesOnlyRecordedPathsAndReviewedCommands() throws {
        let binding = try NativeChatToolReviewBinding(profileID: LocalProfileID(), libraryIncarnation: UUID(),
            threadID: UUID(), paneID: UUID(), selectionGeneration: 1, windowID: UUID(),
            projectGrantID: ProjectGrantID(), projectGrantRevision: 1,
            rootIdentitySHA256: Data(repeating: 1, count: 32), hostGrantID: "fixture", sessionEpoch: UUID())
        let review = try NativeChatToolReview(id: UUID(), executionID: "run", callID: "reviewed",
            binding: binding, action: .init(toolName: "runCommand", relativePath: ".",
                command: .init(observedUTF8: "node check.cjs"), timeoutSeconds: 30),
            approvalMode: "askForApproval", reason: .approvalMode, preparedAtMilliseconds: 1,
            expiresAtMilliseconds: 100).resolving(disposition: .acceptedForThisAttempt, atMilliseconds: 2)
        let completed = try NativeChatToolOutcome(status: .completed, observedAtMilliseconds: 3)
        let command = try NativeChatToolOutcome(status: .completed, observedAtMilliseconds: 3,
            exitCode: 0, output: .init(observedUTF8: "PASS: 2 total checks\n"))
        let failed = try NativeChatToolOutcome(status: .failed, observedAtMilliseconds: 3)
        func row(_ tool: String, _ path: String, _ call: String, _ outcome: NativeChatToolOutcome,
                 review: NativeChatToolReview? = nil) throws -> ChatToolRowPresentation {
            .init(record: try .init(executionID: "run", callID: call, sequence: 1, toolName: tool,
                relativePath: path, requestedAtMilliseconds: 1, outcome: outcome,
                delivery: .delivered, review: review), executionStatus: .complete)
        }
        let rows = try [
            row("editFile", "src/main.swift", "edit", completed),
            row("createFile", "not-written.txt", "failed", failed),
            row("readFile", "README.md", "read", completed),
            row("readFileRange", "README.md", "read-again", completed),
            row("listDirectory", ".", "list", completed),
            row("runCommand", ".", "unreviewed", command),
            row("runCommand", ".", "reviewed", command, review: review),
        ]
        let presentation = ConversationSummaryPresentation(
            items: [.toolHistory(id: "run", rows: rows)], attachment: "fixture.txt", changes: nil)
        XCTAssertTrue(presentation.hasContent)
        XCTAssertEqual(presentation.outputs, ["src/main.swift"])
        XCTAssertEqual(presentation.sources, ["README.md", "fixture.txt"])
        XCTAssertNil(rows[0].scopeLabel, "Summary must not require duplicate path labels in tool rows")
        XCTAssertNil(rows[2].scopeLabel)
        XCTAssertEqual(rows[0].toolLabel, "Editing src/main.swift")
        XCTAssertEqual(rows[2].toolLabel, "Reading README.md")
        XCTAssertEqual(presentation.commands.map(\.record.callID), ["reviewed"])
        XCTAssertEqual(presentation.commands.first?.outcomeLabel, "Completed")
        XCTAssertEqual(presentation.commands.first?.exitCodeLabel, "Exit code: 0")
        XCTAssertEqual(presentation.commands.first?.displayedOutput, "PASS: 2 total checks\n")
        XCTAssertNil(presentation.changes)
    }

    func testEmptyHistoryDoesNotInventSections() {
        let presentation = ConversationSummaryPresentation(items: [], attachment: nil, changes: nil)
        XCTAssertFalse(presentation.hasContent)
    }
}
