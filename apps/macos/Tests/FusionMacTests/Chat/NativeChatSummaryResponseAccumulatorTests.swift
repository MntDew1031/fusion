import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeChatSummaryResponseAccumulatorTests: XCTestCase {

    // MARK: - 1. Streaming Ingestion

    func testStreamingWithAcceptedEvent() throws {
        var accumulator = NativeChatSummaryResponseAccumulator()
        XCTAssertFalse(accumulator.isFinished)
        XCTAssertEqual(accumulator.accumulatedByteCount, 0)

        try accumulator.accept(.accepted)
        XCTAssertFalse(accumulator.isFinished)

        try accumulator.accept(.delta("Fusion summary: "))
        try accumulator.accept(.delta("Turn 1 completed "))
        try accumulator.accept(.delta("successfully."))

        XCTAssertFalse(accumulator.isFinished)
        XCTAssertEqual(accumulator.accumulatedByteCount, "Fusion summary: Turn 1 completed successfully.".utf8.count)

        try accumulator.accept(.completed(
            text: "Fusion summary: Turn 1 completed successfully.",
            finishReason: "stop",
            usage: nil
        ))

        XCTAssertTrue(accumulator.isFinished)
        XCTAssertEqual(try accumulator.finish(), "Fusion summary: Turn 1 completed successfully.")
    }

    func testStreamingWithoutAcceptedEvent() throws {
        var accumulator = NativeChatSummaryResponseAccumulator()

        try accumulator.accept(.delta("Summary line 1.\n"))
        try accumulator.accept(.delta("Summary line 2."))

        try accumulator.accept(.completed(
            text: "Summary line 1.\nSummary line 2.",
            finishReason: "stop",
            usage: nil
        ))

        XCTAssertTrue(accumulator.isFinished)
        XCTAssertEqual(try accumulator.finish(), "Summary line 1.\nSummary line 2.")
    }

    func testVerifiedCompletionPreservesObservedStopAndExactOutputBytes() throws {
        var accumulator = NativeChatSummaryResponseAccumulator()
        XCTAssertThrowsError(try accumulator.finishVerified())
        let output = "Café 🧭\nNext: inspect source."
        try accumulator.accept(.delta("Café 🧭\n"))
        try accumulator.accept(.delta("Next: inspect source."))
        try accumulator.accept(.completed(text: output, finishReason: "stop", usage: nil))

        let result = try accumulator.finishVerified()
        XCTAssertEqual(Array(result.text.utf8), Array(output.utf8))
        XCTAssertEqual(result.finishReason, "stop")
    }

    // MARK: - 2. Non-Streaming Ingestion

    func testNonStreamingCompletedWithNoDeltas() throws {
        var accumulator = NativeChatSummaryResponseAccumulator()

        try accumulator.accept(.completed(
            text: "Complete non-stream summary without deltas.",
            finishReason: "stop",
            usage: nil
        ))

        XCTAssertTrue(accumulator.isFinished)
        XCTAssertEqual(try accumulator.finish(), "Complete non-stream summary without deltas.")
    }

    func testNonStreamingCompletedWithAcceptedEvent() throws {
        var accumulator = NativeChatSummaryResponseAccumulator()

        try accumulator.accept(.accepted)
        try accumulator.accept(.completed(
            text: "Complete non-stream summary after accepted.",
            finishReason: "stop",
            usage: nil
        ))

        XCTAssertTrue(accumulator.isFinished)
        XCTAssertEqual(try accumulator.finish(), "Complete non-stream summary after accepted.")
    }

    // MARK: - 3. Forbidden Events

    func testForbiddenToolActivityRejected() throws {
        var accumulator = NativeChatSummaryResponseAccumulator()

        XCTAssertThrowsError(try accumulator.accept(.toolActivity(toolName: "read_file", path: "test.swift"))) { error in
            XCTAssertEqual(error as? NativeRuntimeError, .unexpectedEvent("Tool activity is not permitted during summary generation."))
        }

        var accumulatorWithDeltas = NativeChatSummaryResponseAccumulator()
        try accumulatorWithDeltas.accept(.delta("Some text"))
        XCTAssertThrowsError(try accumulatorWithDeltas.accept(.toolActivity(toolName: "run_command", path: "build.sh"))) { error in
            XCTAssertEqual(error as? NativeRuntimeError, .unexpectedEvent("Tool activity is not permitted during summary generation."))
        }

        var accumulatorWithWorkspaceCounter = NativeChatSummaryResponseAccumulator()
        XCTAssertThrowsError(try accumulatorWithWorkspaceCounter.accept(
            .workspaceToolActivity(toolName: "readFileRange", path: "README.md", usedCalls: 1, remainingCalls: 23)
        )) { error in
            XCTAssertEqual(error as? NativeRuntimeError, .unexpectedEvent("Tool activity is not permitted during summary generation."))
        }
    }

    func testForbiddenFileProposalRejected() throws {
        var accumulator = NativeChatSummaryResponseAccumulator()

        let proposal = try NativeRuntimeFileProposal(
            contextID: UUID().uuidString.lowercased(), mode: .create,
            text: "# Summary", suggestedName: "README.md")

        XCTAssertThrowsError(try accumulator.accept(.fileProposal(text: "file proposed", finishReason: "stop", usage: nil, proposal: proposal))) { error in
            XCTAssertEqual(error as? NativeRuntimeError, .unexpectedEvent("File proposals are not permitted during summary generation."))
        }
    }

    // MARK: - 4. Malformed Ordering

    func testAcceptedAfterDeltaRejected() throws {
        var accumulator = NativeChatSummaryResponseAccumulator()

        try accumulator.accept(.delta("Initial delta"))
        XCTAssertThrowsError(try accumulator.accept(.accepted)) { error in
            XCTAssertEqual(error as? NativeRuntimeError, .unexpectedEvent("Accepted event received after data."))
        }
    }

    func testDuplicateAcceptedRejected() throws {
        var accumulator = NativeChatSummaryResponseAccumulator()

        try accumulator.accept(.accepted)
        XCTAssertThrowsError(try accumulator.accept(.accepted)) { error in
            XCTAssertEqual(error as? NativeRuntimeError, .unexpectedEvent("Duplicate accepted event."))
        }
    }

    func testEventAfterCompletedRejected() throws {
        var accumulator = NativeChatSummaryResponseAccumulator()

        try accumulator.accept(.completed(text: "Terminal summary", finishReason: "stop", usage: nil))

        XCTAssertThrowsError(try accumulator.accept(.accepted)) { error in
            XCTAssertEqual(error as? NativeRuntimeError, .unexpectedEvent("Received runtime event after completion."))
        }

        XCTAssertThrowsError(try accumulator.accept(.delta("Extra delta"))) { error in
            XCTAssertEqual(error as? NativeRuntimeError, .unexpectedEvent("Received runtime event after completion."))
        }

        XCTAssertThrowsError(try accumulator.accept(.completed(text: "Duplicate terminal", finishReason: "stop", usage: nil))) { error in
            XCTAssertEqual(error as? NativeRuntimeError, .unexpectedEvent("Received runtime event after completion."))
        }

        XCTAssertThrowsError(try accumulator.accept(.toolActivity(toolName: "tool", path: "path"))) { error in
            XCTAssertEqual(error as? NativeRuntimeError, .unexpectedEvent("Received runtime event after completion."))
        }
    }

    // MARK: - 5. Missing Completion

    func testFinishBeforeCompletedThrowsMalformedResponse() {
        let emptyAccumulator = NativeChatSummaryResponseAccumulator()
        XCTAssertThrowsError(try emptyAccumulator.finish()) { error in
            XCTAssertEqual(error as? NativeRuntimeError, .malformedResponse)
        }

        var acceptedOnly = NativeChatSummaryResponseAccumulator()
        try? acceptedOnly.accept(.accepted)
        XCTAssertThrowsError(try acceptedOnly.finish()) { error in
            XCTAssertEqual(error as? NativeRuntimeError, .malformedResponse)
        }

        var deltasOnly = NativeChatSummaryResponseAccumulator()
        try? deltasOnly.accept(.delta("Incomplete deltas"))
        XCTAssertThrowsError(try deltasOnly.finish()) { error in
            XCTAssertEqual(error as? NativeRuntimeError, .malformedResponse)
        }
    }

    // MARK: - 6. Non-Stop Finish Reason

    func testNonStopFinishReasonsRejected() throws {
        var accumulatorNilReason = NativeChatSummaryResponseAccumulator()
        XCTAssertThrowsError(try accumulatorNilReason.accept(.completed(text: "Summary text", finishReason: nil, usage: nil))) { error in
            XCTAssertEqual(error as? NativeRuntimeError, .malformedResponse)
        }

        var accumulatorLength = NativeChatSummaryResponseAccumulator()
        XCTAssertThrowsError(try accumulatorLength.accept(.completed(text: "Truncated summary", finishReason: "length", usage: nil))) { error in
            XCTAssertEqual(error as? NativeRuntimeError, .malformedResponse)
        }

        var accumulatorToolCalls = NativeChatSummaryResponseAccumulator()
        XCTAssertThrowsError(try accumulatorToolCalls.accept(.completed(text: "Tool calls finish", finishReason: "tool_calls", usage: nil))) { error in
            XCTAssertEqual(error as? NativeRuntimeError, .malformedResponse)
        }

        var accumulatorWhitespaceStop = NativeChatSummaryResponseAccumulator()
        XCTAssertThrowsError(try accumulatorWhitespaceStop.accept(.completed(text: "Whitespace stop", finishReason: "stop ", usage: nil))) { error in
            XCTAssertEqual(error as? NativeRuntimeError, .malformedResponse)
        }

        var accumulatorUppercaseStop = NativeChatSummaryResponseAccumulator()
        XCTAssertThrowsError(try accumulatorUppercaseStop.accept(.completed(text: "Uppercase stop", finishReason: "STOP", usage: nil))) { error in
            XCTAssertEqual(error as? NativeRuntimeError, .malformedResponse)
        }
    }

    // MARK: - 7. Empty & Whitespace-Only Text

    func testEmptyOrWhitespaceOnlyTextRejected() throws {
        var accumulatorEmpty = NativeChatSummaryResponseAccumulator()
        XCTAssertThrowsError(try accumulatorEmpty.accept(.completed(text: "", finishReason: "stop", usage: nil))) { error in
            XCTAssertEqual(error as? NativeRuntimeError, .malformedResponse)
        }

        var accumulatorSpaces = NativeChatSummaryResponseAccumulator()
        XCTAssertThrowsError(try accumulatorSpaces.accept(.completed(text: "   ", finishReason: "stop", usage: nil))) { error in
            XCTAssertEqual(error as? NativeRuntimeError, .malformedResponse)
        }

        var accumulatorWhitespace = NativeChatSummaryResponseAccumulator()
        XCTAssertThrowsError(try accumulatorWhitespace.accept(.completed(text: "\n\t  \r\n", finishReason: "stop", usage: nil))) { error in
            XCTAssertEqual(error as? NativeRuntimeError, .malformedResponse)
        }
    }

    // MARK: - 8. Delta & Completed Text Mismatch

    func testDeltaAndCompletedTextMismatchRejected() throws {
        var accumulator = NativeChatSummaryResponseAccumulator()

        try accumulator.accept(.delta("Expected prefix "))
        try accumulator.accept(.delta("and expected suffix."))

        XCTAssertThrowsError(try accumulator.accept(.completed(
            text: "Expected prefix and conflicting suffix.",
            finishReason: "stop",
            usage: nil
        ))) { error in
            XCTAssertEqual(error as? NativeRuntimeError, .malformedResponse)
        }
    }

    // MARK: - 9. Unicode Normalization Byte Mismatch

    func testUnicodeCanonicalEquivalenceByteMismatchRejected() throws {
        // "café" can be represented as:
        // 1. Precomposed: UTF-8 [0x63, 0x61, 0x66, 0xC3, 0xA9] (5 bytes)
        // 2. Decomposed:  UTF-8 [0x63, 0x61, 0x66, 0x65, 0xCC, 0x81] (6 bytes)
        let precomposed = "caf\u{00E9}"
        let decomposed = "cafe\u{0301}"

        // Swift string equality normalizes these as canonically equivalent:
        XCTAssertEqual(precomposed, decomposed)
        XCTAssertNotEqual(Array(precomposed.utf8), Array(decomposed.utf8))

        // When deltas contain precomposed, completed with decomposed must fail byte matching
        var accumulator = NativeChatSummaryResponseAccumulator()
        try accumulator.accept(.delta(precomposed))

        XCTAssertThrowsError(try accumulator.accept(.completed(
            text: decomposed,
            finishReason: "stop",
            usage: nil
        ))) { error in
            XCTAssertEqual(error as? NativeRuntimeError, .malformedResponse)
        }
    }

    // MARK: - 10. Exact Maximum Bytes & Overflow

    func testExactMaximumBytesAcceptedInStreamingMode() throws {
        var accumulator = NativeChatSummaryResponseAccumulator()

        let maxBytes = NativeChatContextCheckpoint.maximumSummaryBytes // 16,384
        let chunk1 = String(repeating: "a", count: maxBytes / 2)
        let chunk2 = String(repeating: "b", count: maxBytes / 2)
        let expected = chunk1 + chunk2

        try accumulator.accept(.delta(chunk1))
        try accumulator.accept(.delta(chunk2))
        XCTAssertEqual(accumulator.accumulatedByteCount, maxBytes)

        try accumulator.accept(.completed(text: expected, finishReason: "stop", usage: nil))
        XCTAssertEqual(try accumulator.finish(), expected)
    }

    func testExactMaximumBytesAcceptedInNonStreamingMode() throws {
        var accumulator = NativeChatSummaryResponseAccumulator()

        let maxBytes = NativeChatContextCheckpoint.maximumSummaryBytes // 16,384
        let text = String(repeating: "x", count: maxBytes)

        try accumulator.accept(.completed(text: text, finishReason: "stop", usage: nil))
        XCTAssertEqual(try accumulator.finish(), text)
    }

    func testDeltaOverflowRejectedWithoutTruncation() throws {
        var accumulator = NativeChatSummaryResponseAccumulator()

        let maxBytes = NativeChatContextCheckpoint.maximumSummaryBytes // 16,384
        let base = String(repeating: "a", count: maxBytes)
        try accumulator.accept(.delta(base))

        // Overflow by 1 byte
        XCTAssertThrowsError(try accumulator.accept(.delta("!"))) { error in
            XCTAssertEqual(error as? NativeRuntimeError, .outputTooLarge)
        }

        // Never truncated to fit: accumulator byte count is still base count
        XCTAssertEqual(accumulator.accumulatedByteCount, maxBytes)

        // Attempting to complete with overflow text is also rejected
        XCTAssertThrowsError(try accumulator.accept(.completed(text: base + "!", finishReason: "stop", usage: nil))) { error in
            XCTAssertEqual(error as? NativeRuntimeError, .outputTooLarge)
        }
    }

    func testNonStreamingCompletedOverflowRejected() throws {
        var accumulator = NativeChatSummaryResponseAccumulator()

        let overflowText = String(repeating: "z", count: NativeChatContextCheckpoint.maximumSummaryBytes + 1)
        XCTAssertThrowsError(try accumulator.accept(.completed(text: overflowText, finishReason: "stop", usage: nil))) { error in
            XCTAssertEqual(error as? NativeRuntimeError, .outputTooLarge)
        }
    }
}
