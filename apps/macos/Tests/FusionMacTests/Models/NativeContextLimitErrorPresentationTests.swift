import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor final class NativeContextLimitErrorPresentationTests: XCTestCase {
    func testContextLimitMessageNamesModelNeededTokensAllowedTokensAndSource() {
        let userSet = NativeContextLimitErrorPresentation.message(
            model: "local-test-9b",
            neededTokens: 9_600,
            allowedTokens: 8_192,
            provenance: .manual
        )
        XCTAssertEqual(
            userSet,
            "This message needs about 9,600 tokens. The limit for local-test-9b is 8,192 (set by you)."
        )

        let reported = NativeContextLimitErrorPresentation.message(
            model: "local-test-9b",
            neededTokens: 40_000,
            allowedTokens: 32_768,
            provenance: .advertised
        )
        XCTAssertEqual(
            reported,
            "This message needs about 40,000 tokens. The limit for local-test-9b is 32,768 (reported by server)."
        )

        let automatic = NativeContextLimitErrorPresentation.message(
            model: "local-test-9b",
            neededTokens: 20_000,
            allowedTokens: 16_384,
            provenance: .fallback
        )
        XCTAssertEqual(
            automatic,
            "This message needs about 20,000 tokens. The limit for local-test-9b is 16,384 (automatic default)."
        )
    }

    func testTerminalPresentationMatchesBannerTextAndExposesOpenModelLimitsButton() throws {
        let diagnostic = try NativeChatFailureDiagnostic(category: .contextExceeded)
        let record = try NativeChatExecutionRecord(
            executionID: "exec-m85-1",
            userMessageID: UUID(),
            assistantMessageID: nil,
            startedAtMilliseconds: 1000,
            completedAtMilliseconds: 2000,
            providerKind: "ollama",
            providerID: "ollama",
            modelID: "local-test-9b",
            status: .error,
            finishReason: nil,
            failureCode: .providerFailure,
            failureDiagnostic: diagnostic
        )
        let expected = NativeContextLimitErrorPresentation.message(
            model: "local-test-9b",
            neededTokens: 9_600,
            allowedTokens: 8_192,
            provenance: .manual
        )
        let presentation = try XCTUnwrap(
            ChatTerminalExecutionPresentation(
                execution: record,
                isRetryEligible: true,
                contextLimitOverrideDetail: expected
            )
        )
        XCTAssertTrue(presentation.modelLimitsAvailable)
        XCTAssertEqual(presentation.detail, expected)
    }
}
