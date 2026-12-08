import XCTest
@testable import FusionMac

/// Fixed native wording for the closed Claude text failure codes. No vendor
/// process, credential or payload is involved: these assert the exact mapping,
/// payload containment, and that existing provider/Codex codes are unchanged.
final class NativeClaudeTextFailurePresentationTests: XCTestCase {
    private static let claudeCodes = [
        "claude-text-process-exit", "claude-text-trailing-frame", "claude-text-missing-result",
        "claude-text-result-state", "claude-text-provider-result", "claude-text-mirror-shape",
        "claude-text-mirror-mismatch", "claude-text-result-mismatch",
    ]

    func testEachClosedClaudeCodeMapsToItsExactFixedMessage() {
        let expected = [
            "claude-text-process-exit":
                "Claude Code stopped before finishing this response [claude-text-process-exit]. Any answer received so far is kept; try again.",
            "claude-text-trailing-frame":
                "Claude Code ended with an incomplete response frame [claude-text-trailing-frame]. Any answer received so far is kept; try again.",
            "claude-text-missing-result":
                "Claude Code ended without a final result for this response [claude-text-missing-result]. Any answer received so far is kept; try again.",
            "claude-text-result-state":
                "Claude did not provide a verifiable complete response [claude-text-result-state]. The unfinished answer is kept; try again.",
            "claude-text-provider-result":
                "Claude Code did not provide a verifiable successful result for this request [claude-text-provider-result]. The unfinished answer is kept; try again.",
            "claude-text-mirror-shape":
                "Claude's verification copy could not be matched to this streamed response [claude-text-mirror-shape]. The unfinished answer is kept; try again.",
            "claude-text-mirror-mismatch":
                "Response verification failed: Claude's verification copy did not match the streamed answer [claude-text-mirror-mismatch]. The unfinished answer is kept.",
            "claude-text-result-mismatch":
                "Response verification failed: Claude's final result could not be verified against the streamed answer [claude-text-result-mismatch]. The unfinished answer is kept.",
        ]
        XCTAssertEqual(Set(expected.keys), Set(Self.claudeCodes))
        for (code, message) in expected {
            XCTAssertEqual(NativeRuntimeFailurePresentation.message(code: code), message, code)
        }
    }

    func testEveryClaudeMessageNamesClaudeAndCarriesItsExactCodeForDiagnosis() {
        for code in Self.claudeCodes {
            let message = NativeRuntimeFailurePresentation.message(code: code)
            XCTAssertTrue(message.contains("[\(code)]"), code)
            XCTAssertTrue(message.contains("Claude"), code)
            XCTAssertNotEqual(message, "Fusion stopped this turn because the model request failed.", code)
            // Fixed wording only: no raw JSON, control characters or unbounded text.
            for fragment in ["{", "}", "\"", "\\"] {
                XCTAssertFalse(message.contains(fragment), code)
            }
            XCTAssertLessThanOrEqual(message.utf8.count, 200, code)
        }
    }

    func testClaudeMessagesAreDistinctSoAReportCanLocalizeTheFailure() {
        let messages = Self.claudeCodes.map { NativeRuntimeFailurePresentation.message(code: $0) }
        XCTAssertEqual(Set(messages).count, Self.claudeCodes.count)
    }

    func testProviderResultDoesNotInventAnAuthenticationOrUsageCause() {
        let message = NativeRuntimeFailurePresentation.message(code: "claude-text-provider-result")
        for invented in ["sign in", "Sign in", "sign-in", "authentic", "Authentic", "API key",
                         "credential", "token", "usage", "Usage", "limit", "quota", "plan",
                         "credit", "billing", "rate", "subscription", "expired"] {
            XCTAssertFalse(message.contains(invented), invented)
        }
        XCTAssertTrue(message.contains("unfinished answer is kept"))
    }

    func testVerificationMismatchesReportVerificationAndKeepTheUnfinishedAnswer() {
        for code in ["claude-text-mirror-mismatch", "claude-text-result-mismatch"] {
            let message = NativeRuntimeFailurePresentation.message(code: code)
            XCTAssertTrue(message.hasPrefix("Response verification failed:"), code)
            XCTAssertTrue(message.contains("unfinished answer is kept"), code)
        }
        // The stream-level classes keep the same retained-answer expectation.
        for code in ["claude-text-process-exit", "claude-text-trailing-frame", "claude-text-missing-result"] {
            XCTAssertTrue(NativeRuntimeFailurePresentation.message(code: code).contains("kept"), code)
        }
    }

    func testUnknownAndReflectedCodesFallBackWithoutEchoingArbitraryText() {
        let hostile = "SECRET-REPLY-TEXT sk-ant-api03-FAKE <script>alert(1)</script>"
        for code in ["claude-text-\(hostile)", "codex-text-\(hostile)", "provider-\(hostile)",
                     hostile, "", "claude-text-", "claude-text-unknown-stage",
                     "CLAUDE-TEXT-PROCESS-EXIT", "claude-text-process-exit "] {
            let message = NativeRuntimeFailurePresentation.message(code: code)
            XCTAssertEqual(message, "Fusion stopped this turn because the model request failed.", code)
            XCTAssertFalse(message.contains("SECRET-REPLY-TEXT"))
            XCTAssertFalse(message.contains("sk-ant"))
            XCTAssertFalse(message.contains("<script>"))
        }
    }

    func testGenericFallbackIsProviderNeutral() {
        let message = NativeRuntimeFailurePresentation.message(code: "provider-failure")
        XCTAssertEqual(message, "Fusion stopped this turn because the model request failed.")
        XCTAssertFalse(message.contains("local"))
    }

    func testProviderAndCodexMappingsKeepSpecificGuidance() {
        XCTAssertEqual(NativeRuntimeFailurePresentation.message(code: "provider-authentication"),
                       "The model server refused authentication. Check the API key and model access in Models settings.")
        XCTAssertEqual(NativeRuntimeFailurePresentation.message(code: "provider-output-incomplete"),
                       "The model server reached its output limit. Continue this response or retry.")
        XCTAssertEqual(NativeRuntimeFailurePresentation.message(code: "tool-call-invalid"),
                       "The model returned an invalid or incomplete tool request. Check tool-calling support for the selected model and try again.")
        XCTAssertEqual(NativeWorkspaceToolLimits.maximumCalls, 96)
        XCTAssertEqual(NativeRuntimeFailurePresentation.message(code: "workspace-call-budget-exhausted"),
                       "The model used all \(NativeWorkspaceToolLimits.maximumCalls) permitted workspace actions. Review recorded activity, then resume the Local Worker task.")
        for guidance in [("provider-request-rejected", "selected model"), ("provider-model-unavailable", "model ID"),
                         ("provider-rate-limited", "Wait briefly"), ("provider-unavailable", "server error"),
                         ("provider-unreachable", "network connection"), ("provider-secure-connection", "certificate"),
                         ("provider-response-invalid", "streaming")] {
            XCTAssertTrue(NativeRuntimeFailurePresentation.message(code: guidance.0).contains(guidance.1), guidance.0)
        }
        // The Codex family still resolves through its own diagnostic type.
        for diagnostic in NativeCodexTextDiagnostic.allCases {
            XCTAssertEqual(NativeRuntimeFailurePresentation.message(code: "codex-text-\(diagnostic.rawValue)"),
                           diagnostic.message, diagnostic.rawValue)
        }
    }
}
