import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeChatAttemptProjectionTests: XCTestCase {
    func testRetryMovesToOriginalSlotAndRetainsUnrelatedLaterTurnAndExactEvidence() throws {
        let source = user("same prompt"), unrelated = user("later prompt"), retry = user("same prompt")
        let answer = assistant("new answer")
        let receipt = try tool(status: .failed, exit: 7, output: "exact\u{301}\noutput")
        let partial = assistant("partial\u{301}\n", reasoning: " exact thought\n")
        let raw: [NativeChatTranscriptItem] = [source, .toolHistory(id: "run", rows: [receipt]), partial,
            try terminal(for: source), unrelated, assistant("unrelated answer"), retry, answer]
        let projected = NativeChatAttemptProjection.items(from: raw, links: [id(retry): id(source)])
        XCTAssertEqual(projected.count, 5)
        XCTAssertEqual(projected[0], retry)
        guard case .previousAttempts(let anchor, let attempts) = projected[1] else { return XCTFail() }
        XCTAssertEqual(anchor, id(retry))
        XCTAssertEqual(attempts.count, 1)
        XCTAssertEqual(attempts[0].id, id(source))
        XCTAssertEqual(Array(try XCTUnwrap(attempts[0].text).utf8), Array("partial\u{301}\n".utf8))
        XCTAssertEqual(attempts[0].reasoning, " exact thought\n")
        XCTAssertEqual(attempts[0].tools, [receipt])
        XCTAssertTrue(attempts[0].commandsRan)
        XCTAssertTrue(attempts[0].status.contains("Failed"))
        XCTAssertEqual(projected[2], answer)
        XCTAssertEqual(Array(projected.suffix(2)), Array(raw[4...5]))
        XCTAssertEqual(raw.count, 8)
    }

    func testUnfinishedResponseKeepsExactPartialTextAndTruncationStatus() throws {
        let source = user("prompt"), retry = user("prompt")
        let context = try NativeChatInheritedResponseContext(userMessageID: id(source), sourceThreadID: UUID(),
            sourceUserMessageID: UUID(), sourceExecutionID: "source-run", sourceSequence: 1,
            status: .interrupted, content: "retained partial\u{301}\n", isTruncated: true,
            providerKind: "codex", providerID: "codex", modelID: "fixture")
        let unfinished = ChatUnfinishedResponsePresentation(context: context)
        let raw = [source, NativeChatTranscriptItem.unfinished(id: .inheritedResponse(id(source)), presentation: unfinished), retry]
        let projected = NativeChatAttemptProjection.items(from: raw, links: [id(retry): id(source)])
        guard case .previousAttempts(_, let attempts) = projected[1] else { return XCTFail() }
        XCTAssertEqual(Array(try XCTUnwrap(attempts[0].text).utf8), Array(unfinished.content.utf8))
        XCTAssertEqual(attempts[0].reasoning, unfinished.reasoning)
        XCTAssertTrue(attempts[0].status.contains(unfinished.title))
        XCTAssertTrue(attempts[0].status.contains(unfinished.detail))
    }

    func testRepeatedRetriesAndSiblingRetryLinksCollapseInAttemptOrder() throws {
        for chain in [true, false] {
            let first = user("prompt"), second = user("prompt"), third = user("prompt")
            let raw = [first, assistant("first partial"), second, assistant("second partial"), third, assistant("final")]
            let result = NativeChatAttemptProjection.items(from: raw,
                links: [id(second): id(first), id(third): id(chain ? second : first)])
            XCTAssertEqual(result.count, 3)
            XCTAssertEqual(result[0], third)
            guard case .previousAttempts(_, let attempts) = result[1] else { return XCTFail() }
            XCTAssertEqual(attempts.map(\.id), [id(first), id(second)])
            XCTAssertEqual(attempts.map(\.text), ["first partial", "second partial"])
            XCTAssertEqual(result[2], raw[5])
            XCTAssertEqual(NativeChatAttemptProjection.items(from: result,
                links: [id(second): id(first), id(third): id(second)]), result)
        }
    }

    func testMissingSourceDifferentBytesAndForwardLinksNeverHideRows() {
        let source = user("Café"), retry = user("Cafe\u{301}")
        let raw = [source, assistant("keep"), retry, assistant("also keep")]
        for links in [[id(retry): id(source)], [id(source): id(retry)], [id(retry): UUID()]] {
            XCTAssertEqual(NativeChatAttemptProjection.items(from: raw, links: links), raw)
        }
        let duplicate = [source, assistant("one"), source, retry]
        XCTAssertEqual(NativeChatAttemptProjection.items(from: duplicate, links: [id(retry): id(source)]), duplicate)
    }

    func testArchivePagesWaitForSourceAndKeepLeadingOrphanResponse() {
        let source = user("prompt"), retry = user("prompt"), orphan = assistant("previous page's response")
        let links = [id(retry): id(source)]
        let newer = [retry, assistant("retry response")]
        XCTAssertEqual(NativeChatAttemptProjection.items(from: newer, links: links), newer)
        let loaded = [orphan, source, assistant("old output")] + newer
        let result = NativeChatAttemptProjection.items(from: loaded, links: links)
        XCTAssertEqual(result.first, orphan)
        XCTAssertEqual(result[1], retry)
        guard case .previousAttempts(_, let attempts) = result[2] else { return XCTFail() }
        XCTAssertEqual(attempts.first?.text, "old output")
    }

    func testDeniedAndUnconfirmedCommandsArePreservedWithoutClaimingExecution() throws {
        for status: NativeChatToolOutcomeStatus in [.denied, .failed, .unknown, .cancelled] {
            let source = user("prompt"), retry = user("prompt")
            let row = try tool(status: status, exit: nil, output: "unchanged receipt")
            let result = NativeChatAttemptProjection.items(from: [source, .toolHistory(id: "run", rows: [row]), retry],
                links: [id(retry): id(source)])
            guard case .previousAttempts(_, let attempts) = result[1] else { return XCTFail() }
            XCTAssertFalse(attempts[0].commandsRan, status.rawValue)
            XCTAssertEqual(attempts[0].tools, [row])
        }
        let source = user("prompt"), retry = user("prompt")
        let row = try tool(status: .completed, exit: nil, output: "observed")
        let result = NativeChatAttemptProjection.items(from: [source, .toolHistory(id: "run", rows: [row]), retry],
            links: [id(retry): id(source)])
        guard case .previousAttempts(_, let attempts) = result[1] else { return XCTFail() }
        XCTAssertTrue(attempts[0].commandsRan)
    }

    private func user(_ text: String) -> NativeChatTranscriptItem {
        .message(.init(role: .user, content: text), metadata: nil)
    }
    private func assistant(_ text: String, reasoning: String? = nil) -> NativeChatTranscriptItem {
        .message(.init(role: .assistant, content: text, reasoning: reasoning), metadata: nil)
    }
    private func id(_ row: NativeChatTranscriptItem) -> UUID {
        guard case .message(let message, _) = row else { preconditionFailure() }
        return message.id
    }
    private func terminal(for user: NativeChatTranscriptItem) throws -> NativeChatTranscriptItem {
        let execution = try NativeChatExecutionRecord(executionID: "run", userMessageID: id(user),
            startedAtMilliseconds: 1, completedAtMilliseconds: 2, providerKind: "codex", providerID: "codex",
            modelID: "fixture", status: .error, failureCode: .runtimeUnavailable)
        return .terminal(id: "run", presentation: try XCTUnwrap(ChatTerminalExecutionPresentation(execution: execution, isRetryEligible: true)))
    }
    private func tool(status: NativeChatToolOutcomeStatus, exit: Int32?, output: String) throws -> ChatToolRowPresentation {
        .init(record: try .init(executionID: "run", callID: "call", sequence: 1, toolName: "runCommand",
            requestedAtMilliseconds: 1, outcome: .init(status: status, observedAtMilliseconds: 2,
                exitCode: exit, output: .init(observedUTF8: output))), executionStatus: .error)
    }
}
