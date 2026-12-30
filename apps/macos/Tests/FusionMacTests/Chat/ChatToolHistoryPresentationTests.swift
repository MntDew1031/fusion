import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class ChatToolHistoryPresentationTests: XCTestCase {
    func testToolsUsePlainWordsWithoutExposingBrowserPathsOrQueries() throws {
        let browser = try NativeChatToolRecord(executionID: "fixture", callID: "site", sequence: 1,
            toolName: "browser_snapshot", relativePath: "example.invalid/path?fixture=hidden",
            requestedAtMilliseconds: 1, outcome: NativeChatToolOutcome(status: .completed, observedAtMilliseconds: 2,
                output: NativeChatToolOutput(observedUTF8: """
                    {"origin":"https://example.invalid","url":"https://example.invalid/path?fixture=hidden","title":"Sample"}
                    """)), delivery: .delivered)
        let edit = try NativeChatToolRecord(executionID: "fixture", callID: "edit", sequence: 2,
            toolName: "editFile", relativePath: "trail.py", requestedAtMilliseconds: 3)
        let browserRow = ChatToolRowPresentation(record: browser, executionStatus: .complete)
        let editRow = ChatToolRowPresentation(record: edit, executionStatus: .running)
        XCTAssertEqual(browserRow.toolLabel, "Reading example.invalid")
        XCTAssertNil(browserRow.scopeLabel, "The collapsed browser row must show only the host and activity")
        XCTAssertNil(browserRow.recordedRelativePath, "A browser scope is not a local file path")
        XCTAssertEqual(browserRow.record.relativePath, "example.invalid/path?fixture=hidden")
        XCTAssertFalse(browserRow.accessibilityLabel.contains("/path"))
        XCTAssertFalse(browserRow.accessibilityLabel.contains("fixture=hidden"))
        XCTAssertEqual(editRow.toolLabel, "Editing trail.py")
        XCTAssertEqual(editRow.outcomeLabel, "Requested · outcome unknown")
        XCTAssertEqual(editRow.record, edit)
    }

    func testRecordedRelativePathsSurviveToolRowLabelDeduplication() throws {
        for (tool, label) in [("readFile", "Reading src/file.swift"),
                              ("readFileRange", "Reading src/file.swift"),
                              ("editFile", "Editing src/file.swift"),
                              ("createFile", "Creating src/file.swift"),
                              ("replaceFile", "Editing src/file.swift"),
                              ("runCommand", "Running a command in src/file.swift")] {
            let record = try NativeChatToolRecord(executionID: "fixture", callID: tool, sequence: 1,
                toolName: tool, relativePath: "src/file.swift", requestedAtMilliseconds: 1)
            let row = ChatToolRowPresentation(record: record, executionStatus: .running)
            XCTAssertEqual(row.recordedRelativePath, "src/file.swift")
            XCTAssertEqual(row.toolLabel, label)
            XCTAssertNil(row.scopeLabel, "The tool row must not repeat its title's path")
            XCTAssertEqual(row.accessibilityLabel.components(separatedBy: "src/file.swift").count, 2)
            XCTAssertEqual(row.record, record)
        }
        let directory = ChatToolRowPresentation(record: try NativeChatToolRecord(executionID: "fixture",
            callID: "list", sequence: 1, toolName: "listDirectory", relativePath: "src", requestedAtMilliseconds: 1),
            executionStatus: .running)
        XCTAssertEqual(directory.scopeLabel, "src", "A title without a path still needs its scope")
        let root = ChatToolRowPresentation(record: try NativeChatToolRecord(executionID: "fixture",
            callID: "root", sequence: 1, toolName: "runCommand", relativePath: ".", requestedAtMilliseconds: 1),
            executionStatus: .running)
        XCTAssertNil(root.recordedRelativePath)
        XCTAssertNil(root.scopeLabel)
    }

    func testDisclosureDurationUsesObservedReceiptsAndDoesNotClaimUnfinishedWorkCompleted() throws {
        let completed = ChatToolRowPresentation(record: try tool("run", call: "one", sequence: 1,
            requestedAt: 1_000, outcome: NativeChatToolOutcome(status: .completed,
                observedAtMilliseconds: 3_100)), executionStatus: .complete)
        let later = ChatToolRowPresentation(record: try tool("run", call: "two", sequence: 2,
            requestedAt: 3_200, outcome: NativeChatToolOutcome(status: .failed,
                observedAtMilliseconds: 4_001)), executionStatus: .error)
        XCTAssertEqual(ChatToolHistoryView.summary(for: [completed, later]), "Worked for 4s")
        XCTAssertEqual(ChatToolHistoryView.accessibilityLabel(for: [completed, later]), "Worked for 4s, 2 tool steps")
        XCTAssertEqual(ChatToolHistoryView.summary(for: [
            ChatToolRowPresentation(record: completed.record, executionStatus: .running)
        ]), "Working")

        let pending = ChatToolRowPresentation(record: try tool("run", call: "three", sequence: 3,
            requestedAt: 4_100), executionStatus: .running)
        XCTAssertEqual(ChatToolHistoryView.summary(for: [completed, pending]), "Working")
        XCTAssertEqual(ChatToolHistoryView.accessibilityLabel(for: [completed, pending]), "Working, 2 tool steps")
        let interrupted = ChatToolRowPresentation(record: pending.record, executionStatus: .interrupted)
        XCTAssertEqual(ChatToolHistoryView.summary(for: [completed, interrupted]), "Work interrupted")
    }

    func testExitCodeIsObservedRatherThanInferredFromOutcomeOrDelivery() throws {
        for (status, exitCode) in [(NativeChatToolOutcomeStatus.completed, Int32(0)), (.failed, 71), (.unknown, 0)] {
            let row = ChatToolRowPresentation(record: try tool("run", call: "code", sequence: 1, requestedAt: 1,
                outcome: NativeChatToolOutcome(status: status, observedAtMilliseconds: 2, exitCode: exitCode),
                delivery: .uncertain), executionStatus: .interrupted)
            XCTAssertEqual(row.exitCodeLabel, "Exit code: \(exitCode)")
            XCTAssertTrue(row.accessibilityLabel.contains("Exit code: \(exitCode)"))
            XCTAssertEqual(row.deliveryLabel, "Runtime delivery uncertain")
            if status == .unknown { XCTAssertEqual(row.outcomeLabel, "Outcome unknown") }
        }
        for status in [NativeChatToolOutcomeStatus.completed, .failed, .denied, .cancelled, .unknown] {
            let row = ChatToolRowPresentation(record: try tool("run", call: "no-code", sequence: 1, requestedAt: 1,
                outcome: NativeChatToolOutcome(status: status, observedAtMilliseconds: 2)), executionStatus: .complete)
            XCTAssertNil(row.exitCodeLabel)
            XCTAssertFalse(row.accessibilityLabel.contains("Exit code"))
        }
    }

    func testOnlyCompletedCommandDiagnosticsAreSecondaryAndSavedBytesRemainExact() throws {
        for status in [NativeChatToolOutcomeStatus.completed, .failed, .denied, .cancelled, .unknown] {
            let original = try NativeChatToolRecord(executionID: "run", callID: "command", sequence: 1,
                toolName: "runCommand", relativePath: ".", requestedAtMilliseconds: 1,
                outcome: NativeChatToolOutcome(status: status, observedAtMilliseconds: 2,
                    detail: "host detail\u{202E}"), delivery: .uncertain)
            let row = ChatToolRowPresentation(record: original, executionStatus: .interrupted)
            XCTAssertEqual(row.detailIsTechnical, status == .completed)
            XCTAssertEqual(row.displayedDetail, "host detail")
            XCTAssertEqual(row.record, original)
            XCTAssertEqual(row.record.outcome?.detail, "host detail\u{202E}")
        }
        let mutation = ChatToolRowPresentation(record: try NativeChatToolRecord(
            executionID: "run", callID: "edit", sequence: 1, toolName: "editFile", relativePath: "file.txt",
            requestedAtMilliseconds: 1, outcome: NativeChatToolOutcome(status: .completed,
                observedAtMilliseconds: 2, detail: "File changed; inspect the diff.")), executionStatus: .complete)
        XCTAssertFalse(mutation.detailIsTechnical)
    }

    func testSavedReviewAnnotationDoesNotConflateDecisionWithToolOutcome() {
        XCTAssertEqual(ChatToolReviewPresentation.label(for: .awaitingDecision, expired: true),
                       "Review expired · no approval is active")
        XCTAssertTrue(ChatToolReviewPresentation.label(for: .awaitingDecision, expired: false)
            .contains("cannot approve or resume"))
        XCTAssertEqual(ChatToolReviewPresentation.label(for: .acceptedForThisAttempt, expired: true),
                       "Approved once for this action")
        XCTAssertEqual(ChatToolReviewPresentation.label(for: .declined, expired: false), "Review declined")
        XCTAssertEqual(ChatToolReviewPresentation.label(for: .interrupted, expired: false),
                       "Review interrupted · no approval retained")
        XCTAssertEqual(ChatToolReviewPresentation.label(for: .cancelled, expired: false),
                       "Review cancelled · no approval retained")
    }

    func testSavedRowsStayWithOriginatingExecutionAcrossRoundTrip() throws {
        let firstUser = UUID(), secondUser = UUID()
        let first = try NativeChatExecutionRecord(
            executionID: "first-run", userMessageID: firstUser,
            startedAtMilliseconds: 1, completedAtMilliseconds: 10,
            providerKind: "codex", providerID: "fixture", modelID: "fixture-model",
            status: .error, failureCode: .providerFailure
        )
        let second = try NativeChatExecutionRecord(
            executionID: "second-run", userMessageID: secondUser,
            startedAtMilliseconds: 11, completedAtMilliseconds: 20,
            providerKind: "codex", providerID: "fixture", modelID: "fixture-model",
            status: .interrupted, failureCode: .appRestart
        )
        let history = try NativeChatToolHistory(records: [
            tool("first-run", call: "one", sequence: 1, requestedAt: 2,
                 outcome: try NativeChatToolOutcome(status: .completed, observedAtMilliseconds: 4,
                     exitCode: 0, output: NativeChatToolOutput(observedUTF8: "saved result")),
                 delivery: .uncertain),
            tool("first-run", call: "two", sequence: 2, requestedAt: 5),
            tool("second-run", call: "three", sequence: 1, requestedAt: 12,
                 outcome: try NativeChatToolOutcome(status: .failed, observedAtMilliseconds: 13, exitCode: 1),
                 delivery: .notDelivered),
        ])
        let thread = try NativeChatThreadRecord(
            id: UUID(), revision: 1, title: "Fixture", titleIsUserDefined: true,
            createdAtMilliseconds: 0, updatedAtMilliseconds: 20,
            messages: [try message(firstUser, at: 1), try message(secondUser, at: 11)],
            executions: [first, second], toolHistory: history
        )
        let restored = try JSONDecoder().decode(
            NativeChatThreadRecord.self, from: JSONEncoder().encode(thread)
        )

        let items = NativeChatTranscriptPresenter.items(for: restored)
        XCTAssertEqual(items.map(\.id), [
            .message(firstUser), .toolHistory("first-run"), .execution("first-run"),
            .message(secondUser), .toolHistory("second-run"), .execution("second-run"),
        ])
        guard case .toolHistory(_, let firstRows) = items[1],
              case .toolHistory(_, let secondRows) = items[4] else {
            return XCTFail("Expected one saved group under each originating user message")
        }
        XCTAssertEqual(firstRows.map(\.record.callID), ["one", "two"])
        XCTAssertEqual(firstRows.map(\.outcomeLabel), ["Completed", "Interrupted · outcome unknown"])
        XCTAssertEqual(firstRows.map(\.deliveryLabel), ["Runtime delivery uncertain", "Runtime delivery unconfirmed"])
        XCTAssertEqual(secondRows.map(\.outcomeLabel), ["Failed"])
        XCTAssertEqual(secondRows.map(\.deliveryLabel), ["Not sent to runtime"])
        XCTAssertEqual(NativeChatTranscriptPresenter.items(for: restored), items)
    }

    func testRequestedDoesNotClaimRunningAndLegacyHasNoFabricatedRows() throws {
        let requested = try tool("run", call: "call", sequence: 1, requestedAt: 2)
        let pending = ChatToolRowPresentation(record: requested, executionStatus: .running)
        XCTAssertEqual(pending.outcomeLabel, "Requested · outcome unknown")
        XCTAssertEqual(pending.deliveryLabel, "Runtime delivery unconfirmed")
        XCTAssertFalse(pending.accessibilityLabel.contains("Running"))

        let userID = UUID()
        let thread = try NativeChatThreadRecord(
            id: UUID(), revision: 1, title: "Old fixture", titleIsUserDefined: true,
            createdAtMilliseconds: 0, updatedAtMilliseconds: 10,
            messages: [try message(userID, at: 1)],
            executions: [try NativeChatExecutionRecord(
                executionID: "old", userMessageID: userID,
                startedAtMilliseconds: 1, completedAtMilliseconds: 10,
                providerKind: "codex", providerID: "fixture", modelID: "fixture-model",
                status: .interrupted, failureCode: .appRestart)]
        )
        XCTAssertEqual(NativeChatTranscriptPresenter.items(for: thread).map(\.id), [
            .message(userID), .execution("old"),
        ])
    }

    func testOutcomeAndModelDeliveryRemainIndependentWithBoundedOutputProvenance() throws {
        let longOutput = String(repeating: "界", count: 700)
        let saved = NativeChatToolOutput(observedUTF8: longOutput)
        let completed = ChatToolRowPresentation(
            record: try tool("run", call: "completed", sequence: 1, requestedAt: 2,
                outcome: NativeChatToolOutcome(status: .completed, observedAtMilliseconds: 3,
                    exitCode: 0, output: saved), delivery: .uncertain),
            executionStatus: .complete
        )
        XCTAssertEqual(completed.outcomeLabel, "Completed")
        XCTAssertEqual(completed.deliveryLabel, "Runtime delivery uncertain")
        XCTAssertLessThanOrEqual(try XCTUnwrap(completed.output).excerpt.utf8.count, 2_048)
        XCTAssertTrue(try XCTUnwrap(completed.output).isTruncated)
        XCTAssertTrue(completed.outputIsIncomplete)
        XCTAssertEqual(completed.output?.totalByteCount, longOutput.utf8.count)
        XCTAssertTrue(try XCTUnwrap(completed.outputDescription).contains("Stored excerpt"))
        XCTAssertTrue(try XCTUnwrap(completed.outputDescription).contains("Remaining observed bytes are unavailable"))
        XCTAssertEqual(completed.outputDigest?.count, 64)

        let denied = ChatToolRowPresentation(
            record: try tool("run", call: "denied", sequence: 2, requestedAt: 4,
                outcome: NativeChatToolOutcome(status: .denied, observedAtMilliseconds: 5),
                delivery: .delivered),
            executionStatus: .complete
        )
        let cancelled = ChatToolRowPresentation(
            record: try tool("run", call: "cancelled", sequence: 3, requestedAt: 6,
                outcome: NativeChatToolOutcome(status: .cancelled, observedAtMilliseconds: 7),
                delivery: .delivered),
            executionStatus: .complete
        )
        let unknown = ChatToolRowPresentation(
            record: try tool("run", call: "unknown", sequence: 4, requestedAt: 8,
                outcome: NativeChatToolOutcome(status: .unknown, observedAtMilliseconds: 9),
                delivery: .uncertain),
            executionStatus: .complete
        )
        XCTAssertEqual(denied.outcomeLabel, "Denied")
        XCTAssertEqual(cancelled.outcomeLabel, "Cancelled")
        XCTAssertEqual(unknown.outcomeLabel, "Outcome unknown")
        XCTAssertEqual(unknown.deliveryLabel, "Runtime delivery uncertain")
        XCTAssertEqual(denied.deliveryLabel, "Result shared with the model")
    }

    func testDisplayedOutputExcludesControlAndDirectionFormatting() throws {
        let observed = "before\u{001B}[31m\u{202E}after\n\tend"
        let row = ChatToolRowPresentation(
            record: try tool("run", call: "safe-display", sequence: 1, requestedAt: 2,
                outcome: NativeChatToolOutcome(status: .completed, observedAtMilliseconds: 3,
                    output: NativeChatToolOutput(observedUTF8: observed)),
                delivery: .delivered),
            executionStatus: .complete
        )
        XCTAssertEqual(row.displayedOutput, "before[31mafter\n\tend")
        XCTAssertTrue(row.outputWasSanitized(try XCTUnwrap(row.displayedOutput)))
        XCTAssertEqual(row.output?.excerpt, observed, "The digest still describes original observed bytes")
        XCTAssertEqual(row.outputDescription, "Stored output: all \(observed.utf8.count) observed UTF-8 bytes.")
        XCTAssertFalse(row.outputIsIncomplete)
    }

    func testNativeSourceTruncationAndHostDetailStayExplicit() throws {
        let observed = "captured suffix"
        let row = ChatToolRowPresentation(
            record: try tool("run", call: "source-truncated", sequence: 1, requestedAt: 2,
                outcome: NativeChatToolOutcome(
                    status: .failed, observedAtMilliseconds: 3,
                    output: NativeChatToolOutput(observedUTF8: observed, sourceTruncated: true),
                    detail: "timeout\u{001B}\u{202E} while running"
                ), delivery: .uncertain),
            executionStatus: .error
        )
        XCTAssertEqual(row.output?.isTruncated, false)
        XCTAssertTrue(row.outputIsIncomplete)
        XCTAssertTrue(try XCTUnwrap(row.outputDescription).contains("Native source output was already truncated"))
        XCTAssertEqual(row.displayedDetail, "timeout while running")
        XCTAssertEqual(row.outcomeLabel, "Failed")
        XCTAssertEqual(row.deliveryLabel, "Runtime delivery uncertain")
    }

    func testMovePathActivityLabelDistinguishesRenameFromMove() throws {
        XCTAssertEqual(ChatToolDisplayText.activity("movePath", path: "snacks.md"), "Renaming snacks.md")
        XCTAssertEqual(ChatToolDisplayText.activity("movePath", path: "snacks.md", destination: "treats.md"), "Renaming snacks.md")
        XCTAssertEqual(ChatToolDisplayText.activity("movePath", path: "notes/snacks.md", destination: "notes/treats.md"), "Renaming notes/snacks.md")
        XCTAssertEqual(ChatToolDisplayText.activity("movePath", path: "snacks.md", destination: "archive/snacks.md"), "Moving snacks.md")
        XCTAssertEqual(ChatToolDisplayText.activity("movePath"), "Renaming a file")

        let binding = try NativeChatToolReviewBinding(
            profileID: LocalProfileID(), libraryIdentity: .archive(incarnation: UUID()), threadID: UUID(),
            paneID: UUID(), selectionGeneration: 1, windowID: UUID(), projectGrantID: ProjectGrantID(),
            projectGrantRevision: 1, rootIdentitySHA256: Data(repeating: 1, count: 32),
            hostGrantID: "host-grant", sessionEpoch: UUID()
        )
        let contents = try NativeChatToolContentFingerprint(observedUTF8: "old")
        let identity = Data(repeating: 1, count: 32)

        let renameAction = try NativeChatToolReviewAction(
            toolName: "movePath", relativePath: "snacks.md", destination: "treats.md",
            sourceIdentitySHA256: identity, oldContent: contents
        )
        let renameReview = try NativeChatToolReview(
            id: UUID(), executionID: "run", callID: "rename", binding: binding, action: renameAction,
            approvalMode: "askForApproval", reason: .approvalMode, preparedAtMilliseconds: 10, expiresAtMilliseconds: 10_000
        )
        let renameRow = ChatToolRowPresentation(
            record: try NativeChatToolRecord(
                executionID: "run", callID: "rename", sequence: 1,
                toolName: "movePath", relativePath: "snacks.md",
                requestedAtMilliseconds: 10, review: renameReview
            ),
            executionStatus: .running
        )
        XCTAssertEqual(renameRow.toolLabel, "Renaming snacks.md")

        let moveAction = try NativeChatToolReviewAction(
            toolName: "movePath", relativePath: "snacks.md", destination: "archive/snacks.md",
            sourceIdentitySHA256: identity, oldContent: contents
        )
        let moveReview = try NativeChatToolReview(
            id: UUID(), executionID: "run", callID: "move", binding: binding, action: moveAction,
            approvalMode: "askForApproval", reason: .approvalMode, preparedAtMilliseconds: 11, expiresAtMilliseconds: 10_000
        )
        let moveRow = ChatToolRowPresentation(
            record: try NativeChatToolRecord(
                executionID: "run", callID: "move", sequence: 2,
                toolName: "movePath", relativePath: "snacks.md",
                requestedAtMilliseconds: 11, review: moveReview
            ),
            executionStatus: .running
        )
        XCTAssertEqual(moveRow.toolLabel, "Moving snacks.md")
    }

    private func tool(
        _ executionID: String, call: String, sequence: Int, requestedAt: Int64,
        outcome: NativeChatToolOutcome? = nil,
        delivery: NativeChatToolDelivery = .pending
    ) throws -> NativeChatToolRecord {
        try NativeChatToolRecord(
            executionID: executionID, callID: call, sequence: sequence,
            toolName: "command", relativePath: "src/fixture.swift",
            requestedAtMilliseconds: requestedAt, outcome: outcome, delivery: delivery
        )
    }

    private func message(_ id: UUID, at milliseconds: Int64) throws -> NativeChatMessageRecord {
        try NativeChatMessageRecord(
            id: id, role: .user, content: "Fixture prompt", createdAtMilliseconds: milliseconds
        )
    }
}
