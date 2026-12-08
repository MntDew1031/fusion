import XCTest
@testable import FusionMac

final class NativeLocalWorkerTaskPresentationTests: XCTestCase {

    // MARK: - Leading Blank Lines & Newlines

    func testLeadingBlankLinesAndNewlinesAreSkipped() {
        let prompt = """


           \t

        Implement the task brief derivation function
        Second line with details
        Third line with extra instructions
        """
        let result = NativeLocalWorkerTaskPresentation.taskRowBrief(from: prompt)
        XCTAssertEqual(result, "Implement the task brief derivation function")
    }

    func testCRLFLineEndingsWithLeadingBlanks() {
        let prompt = "\r\n  \r\n\t  \r\nFirst valid task line\r\nSecond line"
        let result = NativeLocalWorkerTaskPresentation.taskRowBrief(from: prompt)
        XCTAssertEqual(result, "First valid task line")
    }

    // MARK: - Whitespace-Only & Empty Input

    func testEmptyStringReturnsEmptyBrief() {
        XCTAssertEqual(NativeLocalWorkerTaskPresentation.taskRowBrief(from: ""), "")
    }

    func testWhitespaceOnlyPromptReturnsEmptyBrief() {
        let whitespaceInputs = [
            " ",
            "    ",
            "\t\t",
            "\n\n\n",
            "\r\n  \r\n \t \r\n",
            "   \n   \t   \n    "
        ]
        for input in whitespaceInputs {
            XCTAssertEqual(
                NativeLocalWorkerTaskPresentation.taskRowBrief(from: input),
                "",
                "Expected empty string for whitespace input: \(input.debugDescription)"
            )
        }
    }

    func testSurroundingWhitespaceIsTrimmed() {
        let prompt = "   \t  Fix the authentication refresh flow   \t  \nSecondary text"
        let result = NativeLocalWorkerTaskPresentation.taskRowBrief(from: prompt)
        XCTAssertEqual(result, "Fix the authentication refresh flow")
    }

    // MARK: - 120-Character Boundary

    func testUnder120CharactersPreservedInFull() {
        let shortPrompt = "Run the migration script on staging"
        XCTAssertEqual(
            NativeLocalWorkerTaskPresentation.taskRowBrief(from: shortPrompt),
            shortPrompt
        )
    }

    func testExactly120CharactersPreservedInFull() {
        let exact120 = String(repeating: "A", count: 120)
        let result = NativeLocalWorkerTaskPresentation.taskRowBrief(from: exact120)
        XCTAssertEqual(result.count, 120)
        XCTAssertEqual(result, exact120)
    }

    func testOver120CharactersSafelyTruncatedTo120() {
        let over120 = String(repeating: "B", count: 200)
        let result = NativeLocalWorkerTaskPresentation.taskRowBrief(from: over120)
        XCTAssertEqual(result.count, 120)
        XCTAssertEqual(result, String(repeating: "B", count: 120))
    }

    func test121CharactersTruncatedTo120() {
        let text121 = String(repeating: "C", count: 120) + "X"
        let result = NativeLocalWorkerTaskPresentation.taskRowBrief(from: text121)
        XCTAssertEqual(result.count, 120)
        XCTAssertEqual(result, String(repeating: "C", count: 120))
        XCTAssertFalse(result.hasSuffix("X"))
    }

    func testTrailingNewlinesDoNotAffect120Limit() {
        let firstLine = String(repeating: "D", count: 150)
        let prompt = "\(firstLine)\nSecond line with 200 characters"
        let result = NativeLocalWorkerTaskPresentation.taskRowBrief(from: prompt)
        XCTAssertEqual(result.count, 120)
        XCTAssertEqual(result, String(repeating: "D", count: 120))
    }

    // MARK: - Unicode Character Safety

    func testUnicodeEmojiAndGraphemeClusterSafety() {
        // Multi-scalar emoji sequences (family: 👨‍👩‍👧‍👦 = 1 Character)
        let familyEmoji = "👨‍👩‍👧‍👦"
        let familyPrompt = String(repeating: familyEmoji, count: 150)
        let result = NativeLocalWorkerTaskPresentation.taskRowBrief(from: familyPrompt)
        XCTAssertEqual(result.count, 120)
        XCTAssertEqual(result, String(repeating: familyEmoji, count: 120))
    }

    func testUnicodeCombiningDiacriticsSafety() {
        // "e" + combining acute accent "\u{0301}" = "é" (1 Character)
        let combiningE = "e\u{0301}"
        let combiningPrompt = String(repeating: combiningE, count: 140)
        let result = NativeLocalWorkerTaskPresentation.taskRowBrief(from: combiningPrompt)
        XCTAssertEqual(result.count, 120)
        XCTAssertEqual(result, String(repeating: combiningE, count: 120))
    }

    func testUnicodeFlagEmojiSafety() {
        // Flag emoji (regional indicator pair: 🇯🇵 = 1 Character)
        let flag = "🇯🇵"
        let flagPrompt = String(repeating: flag, count: 130)
        let result = NativeLocalWorkerTaskPresentation.taskRowBrief(from: flagPrompt)
        XCTAssertEqual(result.count, 120)
        XCTAssertEqual(result, String(repeating: flag, count: 120))
    }

    func testMixedMultiByteAndScriptSafety() {
        let mixedPrompt = "🚀 Рефакторинг 認証システム: 日本語テキストとEmojiを含めた長いプロンプト行です。"
        let result = NativeLocalWorkerTaskPresentation.taskRowBrief(from: mixedPrompt)
        XCTAssertEqual(result, mixedPrompt)
        XCTAssertLessThanOrEqual(result.count, 120)
    }

    // MARK: - Determinism

    func testDeterminismAcrossRepeatedInvocations() {
        let prompt = """
        \n   \n
        Refactor the token accounting module for Local Worker tasks
        Additional context on line 2
        """
        let firstRun = NativeLocalWorkerTaskPresentation.taskRowBrief(from: prompt)
        let secondRun = NativeLocalWorkerTaskPresentation.taskRowBrief(from: prompt)
        let thirdRun = NativeLocalWorkerTaskPresentation.taskRowBrief(from: prompt)

        XCTAssertEqual(firstRun, secondRun)
        XCTAssertEqual(secondRun, thirdRun)
        XCTAssertEqual(firstRun, "Refactor the token accounting module for Local Worker tasks")
    }

    func testIdempotenceOnDerivedBrief() {
        let prompt = "   Optimize SwiftUI view updates in task queue   \nMore info"
        let derived = NativeLocalWorkerTaskPresentation.taskRowBrief(from: prompt)
        let rederived = NativeLocalWorkerTaskPresentation.taskRowBrief(from: derived)
        XCTAssertEqual(derived, rederived)
    }

    func testUncertainDeliveryCancellationIsOnlyOfferedForResumablePhases() {
        for phase in [
            NativeLocalWorkerTaskStore.Phase.ready,
            .interrupted,
            .pausedNeedsRevalidation
        ] {
            XCTAssertTrue(
                NativeLocalWorkerTaskPresentation.shouldOfferUncertainDeliveryCancellation(
                    hasUncertainDelivery: true, phase: phase
                ),
                "Expected \(phase) to offer one review-and-cancel action."
            )
        }

        for phase in [
            NativeLocalWorkerTaskStore.Phase.running,
            .finalizing,
            .cancelling,
            .cancelled,
            .completed,
            .failed
        ] {
            XCTAssertFalse(
                NativeLocalWorkerTaskPresentation.shouldOfferUncertainDeliveryCancellation(
                    hasUncertainDelivery: true, phase: phase
                ),
                "Expected terminal or active \(phase) to hide dormant cancellation."
            )
        }
        XCTAssertFalse(
            NativeLocalWorkerTaskPresentation.shouldOfferUncertainDeliveryCancellation(
                hasUncertainDelivery: false, phase: .interrupted
            )
        )
    }
}
