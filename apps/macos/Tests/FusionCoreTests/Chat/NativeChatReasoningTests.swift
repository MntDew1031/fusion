import Foundation
import XCTest
@testable import FusionCore

final class NativeChatReasoningTests: XCTestCase {
    func testContextualAssistantRetainsCombined1152KiBAndLegacyBufferStaysBounded() throws {
        let longAnswer = String(repeating: "a", count: 1_024 * 1_024)
        let reasoning = String(repeating: "r", count: 128 * 1_024)
        let record = try NativeChatMessageRecord(role: .assistant, content: longAnswer, reasoning: reasoning)
        XCTAssertEqual(try JSONDecoder().decode(NativeChatMessageRecord.self, from: JSONEncoder().encode(record)), record)
        XCTAssertNoThrow(try NativeChatMessageRecord(role: .assistant, content: longAnswer + "x", reasoning: reasoning))
        XCTAssertEqual(NativeChatLibraryLimits.maximumAssistantMessageBytes, 1_152 * 1_024)

        let answer = String(repeating: "a", count: 128 * 1_024)
        var legacy = NativeChatResponseBuffer()
        XCTAssertEqual(try legacy.append(answer), .overflowedAndFrozen)
        XCTAssertEqual(legacy.snapshot.content.utf8.count, 16_384)
        var ordinary = NativeChatResponseBuffer(maximumUTF8Bytes: 262_144)
        XCTAssertEqual(try ordinary.append(answer), .appended)
        XCTAssertEqual(try ordinary.append(reasoning), .appended)
        XCTAssertEqual(try ordinary.append("x"), .overflowedAndFrozen)
        XCTAssertEqual(ordinary.snapshot.content.utf8.count, 262_144)
        XCTAssertEqual(NativeChatLibraryLimits.maximumMessageBytes, 16_384)
        XCTAssertEqual(NativeChatLibraryLimits.maximumUserMessageBytes, 524_288)
    }

    func testReasoningRecordIsBackwardCompatibleAndSurvivesRoundTrip() throws {
        let message = try NativeChatMessageRecord(role: .assistant, content: "Answer.")
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(message)) as? [String: Any])
        object["reasoning"] = "Check carefully."
        let decoded = try JSONDecoder().decode(NativeChatMessageRecord.self, from: JSONSerialization.data(withJSONObject: object))
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded)) as? [String: Any])
        XCTAssertEqual(encoded["reasoning"] as? String, "Check carefully.")
        XCTAssertEqual(decoded.content, "Answer.")
        XCTAssertEqual(try JSONDecoder().decode(NativeChatMessageRecord.self, from: JSONEncoder().encode(message)), message)
    }
    func testLeadingThinkBlockSeparatesAtEveryChunkBoundaryWithoutLosingMalformedText() {
        let text = "<think>Check carefully.</think>Answer."
        for count in 1...text.count {
            let prefix = String(text.prefix(count))
            let projection = NativeChatReasoningContent(prefix)
            if prefix.hasPrefix("<think>") {
                if prefix.contains("</think>") {
                    XCTAssertEqual(projection.reasoning, "Check carefully.")
                    XCTAssertEqual(projection.answer, String(prefix.dropFirst("<think>Check carefully.</think>".count)))
                } else {
                    XCTAssertEqual(projection.reasoning ?? "", String(prefix.dropFirst(7)))
                    XCTAssertEqual(projection.answer, "")
                }
            } else { XCTAssertEqual(projection.answer, prefix) }
        }
        for text in ["<thi", "<think nope>literal", "Example: <think>literal</think>", "ordinary answer"] {
            XCTAssertEqual(NativeChatReasoningContent(text).answer, text)
            XCTAssertNil(NativeChatReasoningContent(text).reasoning)
        }
        XCTAssertEqual(NativeChatReasoningContent("<think>unfinished</thi").reasoning, "unfinished</thi")
    }

    func testStreamingDelimiterHoldReleasesMalformedTextAndKeepsSeparateReasoning() {
        for text in ["<", "<th", "<think", " \n<thi"] {
            let streaming = NativeChatReasoningContent(text, reasoning: "Separate thought", isStreaming: true)
            XCTAssertEqual(streaming.answer, "")
            XCTAssertEqual(streaming.reasoning, "Separate thought")
            XCTAssertEqual(NativeChatReasoningContent(text).answer, text)
        }
        for text in ["<thistle", "<think nope>", "Here is <thi", "ordinary text"] {
            XCTAssertEqual(NativeChatReasoningContent(text, isStreaming: true).answer, text)
        }
    }

    func testLoneClosingThinkTagSeparatesReasoningOnlyWhenUnambiguous() {
        let separated = NativeChatReasoningContent("Check carefully.</think>Answer.")
        XCTAssertEqual(separated.reasoning, "Check carefully.")
        XCTAssertEqual(separated.answer, "Answer.")

        for literal in [
            "Check carefully.</think>Answer with </think> another marker.",
            "Answer first, then <think>literal</think> example.",
            "```xml\n</think>\n```\nAnswer.",
            "~~~xml\n</think>\n~~~\nAnswer.",
            "The literal marker `</think>` is documentation.",
            "The literal marker ``</think>`` is documentation.",
            "    </think>\n\nAnswer.",
            "    <think>x</think>",
            "```swift\nlet delimiter = \"```\"\n</think>\n```",
        ] {
            XCTAssertEqual(NativeChatReasoningContent(literal).answer, literal)
            XCTAssertNil(NativeChatReasoningContent(literal).reasoning)
        }
        let separateField = NativeChatReasoningContent("Answer with </think> example.", reasoning: "Separate thought.")
        XCTAssertEqual(separateField.answer, "Answer with </think> example.")
        XCTAssertEqual(separateField.reasoning, "Separate thought.")
        let afterCode = NativeChatReasoningContent("~~~text\nExample.\n~~~\nCheck.</think>Answer.")
        XCTAssertEqual(afterCode.reasoning, "~~~text\nExample.\n~~~\nCheck.")
        XCTAssertEqual(afterCode.answer, "Answer.")
    }

    func testKnownReasoningStreamHoldsUntaggedPrefixUntilClosingTag() {
        for prefix in ["Check", "Check carefully.", "Check carefully.</thi"] {
            XCTAssertEqual(NativeChatReasoningContent(prefix, isStreaming: true,
                canContainUntaggedReasoning: true).answer, "")
        }
        let separated = NativeChatReasoningContent("Check carefully.</think>Answer.",
            isStreaming: true, canContainUntaggedReasoning: true)
        XCTAssertEqual(separated.reasoning, "Check carefully.")
        XCTAssertEqual(separated.answer, "Answer.")
        XCTAssertEqual(NativeChatReasoningContent("Check carefully.", isStreaming: true).answer, "Check carefully.")
        XCTAssertEqual(NativeChatReasoningContent("Plain answer.", canContainUntaggedReasoning: true).answer, "Plain answer.")
    }

    func testReasoningSharesExistingRecordBudgetAndRejectsUserOrEmptyReasoning() throws {
        XCTAssertThrowsError(try NativeChatMessageRecord(role: .user, content: "Prompt", reasoning: "Private"))
        XCTAssertThrowsError(try NativeChatMessageRecord(role: .assistant, content: "Answer", reasoning: ""))
        XCTAssertNoThrow(try NativeChatMessageRecord(role: .assistant, content: "Answer",
            reasoning: String(repeating: "x", count: NativeChatLibraryLimits.maximumAssistantMessageBytes)))
        let thought = try NativeChatMessageRecord(role: .assistant, content: "", reasoning: "Still thinking")
        XCTAssertEqual(thought.reasoning, "Still thinking")
    }

}
