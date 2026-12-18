import XCTest
import FusionCore
@testable import FusionMac

final class NativeRuntimeDiagnosticTests: XCTestCase {
    func test78XReplyDiagnosticsSurvivePersistenceAndReachChatPresentation() throws {
        for (category, message) in [
            (NativeChatFailureDiagnostic.Category.emptyReply, "stopped without an answer or tool call"),
            (.reasoningOnly, "sent reasoning but no answer"),
            (.errorEnvelope, "returned an error instead of a response stream"),
        ] {
            let error = NativeRuntimeError.runtimeFailure(code: category.rawValue, message: "fixture provider body")
            let saved = try XCTUnwrap(NativeRuntimeFailurePresentation.savedDiagnostic(for: error))
            let restored = try JSONDecoder().decode(NativeChatFailureDiagnostic.self, from: JSONEncoder().encode(saved))
            XCTAssertEqual(restored.category, category)
            let detail = try XCTUnwrap(ChatSavedFailurePresentation.detail(for: .providerFailedWithoutOutput, diagnostic: restored))
            XCTAssertTrue(detail.contains(message), detail)
            XCTAssertFalse(detail.contains("fixture provider body"))
        }
    }

    func test77A2RuntimeReportsOversizedNewestInputPlainly() {
        let code = "provider-newest-input-too-large"
        XCTAssertEqual(NativeRuntimeFailurePresentation.message(code: code),
                       "Your newest message and attachments are too large for this model’s input budget. Shorten them and try again. Your chat history is kept.")
        XCTAssertEqual(NativeRuntimeFailurePresentation.savedDiagnostic(for:
            NativeRuntimeError.runtimeFailure(code: code, message: "Untrusted failure"))?.category, .contextExceeded)
    }

    func test75BStopMessagesIdentifyTheActor() {
        XCTAssertEqual(NativeRuntimeFailurePresentation.message(code: "provider-tool-invalid-streak"),
                       "Fusion stopped this turn after the model sent 3 invalid tool calls.")
        XCTAssertEqual(NativeRuntimeFailurePresentation.message(code: "provider-output-budget-overrun"),
                       "The model server sent an invalid response.")
    }

    func test74XLanFailureProofIsStrictDurableAndOffersSettingsOnlyForExactRetryableFailure() throws {
        func decode(_ code: String, _ fields: String) throws -> NativeRuntimeOutputEnvelope {
            let json = """
            {"type":"failure","requestId":"fixture","code":"\(code)","message":"PRIVATE_BODY_TOKEN",\(fields)}
            """
            return try JSONDecoder().decode(NativeRuntimeOutputEnvelope.self, from: Data(json.utf8))
        }
        for transport in ["EHOSTUNREACH", "ENETUNREACH", "EADDRNOTAVAIL"] {
            let envelope = try decode("provider-connection-failed-before-request",
                "\"transportCode\":\"\(transport)\",\"providerOutputObserved\":false,\"localNetworkEndpoint\":true")
            let error = NativeRuntimeError.runtimeFailure(code: try XCTUnwrap(envelope.code),
                message: try XCTUnwrap(envelope.message), provider: try XCTUnwrap(envelope.providerFailure))
            let diagnostic = try XCTUnwrap(NativeRuntimeFailurePresentation.savedDiagnostic(for: error))
            XCTAssertTrue(String(decoding: try JSONEncoder().encode(diagnostic), as: UTF8.self)
                .contains(#""localNetworkEndpoint":true"#))
            let running = try NativeChatExecutionRecord(executionID: "lan", userMessageID: UUID(),
                startedAtMilliseconds: 1, providerKind: "custom", providerID: "fixture", modelID: "fixture", status: .running)
            let failed = try running.transitioning(status: .error, completedAtMilliseconds: 2,
                failureCode: .providerConnectionFailedBeforeRequest, failureDiagnostic: diagnostic)
            XCTAssertThrowsError(try running.transitioning(status: .error, completedAtMilliseconds: 2,
                failureCode: .providerFailure, failureDiagnostic: diagnostic))
            let restored = try JSONDecoder().decode(NativeChatExecutionRecord.self, from: JSONEncoder().encode(failed))
            let presentation = try XCTUnwrap(ChatTerminalExecutionPresentation(execution: restored, isRetryEligible: true))
            XCTAssertTrue(presentation.localNetworkSettingsAvailable)
            XCTAssertTrue(try XCTUnwrap(presentation.detail).contains("macOS may be blocking Fusion's Local Network access"))
            XCTAssertTrue(presentation.isRetryEligible)
            XCTAssertFalse(String(decoding: try JSONEncoder().encode(failed), as: UTF8.self).contains("PRIVATE_BODY_TOKEN"))
        }
        for (code, fields) in [
            ("provider-unreachable", #""transportCode":"EHOSTUNREACH","providerOutputObserved":false,"localNetworkEndpoint":true"#),
            ("provider-stream-disconnected", #""transportCode":"EHOSTUNREACH","providerOutputObserved":false,"localNetworkEndpoint":true"#),
            ("provider-connection-failed-before-request", #""transportCode":"ECONNREFUSED","providerOutputObserved":false,"localNetworkEndpoint":true"#),
            ("provider-connection-failed-before-request", #""transportCode":"EHOSTUNREACH","providerOutputObserved":true,"localNetworkEndpoint":true"#),
            ("provider-connection-failed-before-request", #""transportCode":"EHOSTUNREACH","localNetworkEndpoint":true"#),
            ("provider-connection-failed-before-request", #""providerOutputObserved":false,"localNetworkEndpoint":true"#),
            ("provider-connection-failed-before-request", #""transportCode":"EHOSTUNREACH","providerOutputObserved":false,"localNetworkEndpoint":false"#),
            ("provider-connection-failed-before-request", #""transportCode":"EHOSTUNREACH","providerOutputObserved":false,"localNetworkEndpoint":null"#),
        ] {
            XCTAssertThrowsError(try decode(code, fields), "\(code): \(fields)")
        }
        let publicFailure = try decode("provider-connection-failed-before-request",
            #""transportCode":"EHOSTUNREACH","providerOutputObserved":false"#)
        let publicDiagnostic = try XCTUnwrap(NativeRuntimeFailurePresentation.savedDiagnostic(for:
            NativeRuntimeError.runtimeFailure(code: "provider-connection-failed-before-request", message: "PRIVATE_BODY_TOKEN",
                provider: try XCTUnwrap(publicFailure.providerFailure))))
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(publicDiagnostic), as: UTF8.self)
            .contains("localNetworkEndpoint"))
    }

    func test74WPersistedDiagnosticHasOnlyBoundedStaticFieldsAndReadsOldExecutions() throws {
        let error = NativeRuntimeError.runtimeFailure(code: "provider-unavailable", message: "PRIVATE_BODY_TOKEN",
            provider: try .init(httpStatus: 503, providerCode: nil, errorBodyType: "json"))
        let diagnostic = try XCTUnwrap(NativeRuntimeFailurePresentation.savedDiagnostic(for: error))
        XCTAssertEqual(diagnostic.details, "Server unavailable. HTTP 503. Error body type: JSON.")
        let running = try NativeChatExecutionRecord(executionID: "diagnostic", userMessageID: UUID(),
            startedAtMilliseconds: 1, providerKind: "custom", providerID: "fixture", modelID: "fixture", status: .running)
        let failed = try running.transitioning(status: .error, completedAtMilliseconds: 2,
            failureCode: .providerFailure, failureDiagnostic: diagnostic)
        let bytes = try JSONEncoder().encode(failed)
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("PRIVATE_BODY_TOKEN"))
        XCTAssertEqual(try JSONDecoder().decode(NativeChatExecutionRecord.self, from: bytes), failed)
        XCTAssertEqual(ChatTerminalExecutionPresentation(execution: failed, isRetryEligible: true)?.failureDetails,
            diagnostic.details)
        let old = try running.transitioning(status: .error, completedAtMilliseconds: 2, failureCode: .providerFailure)
        let oldBytes = try JSONEncoder().encode(old)
        XCTAssertFalse(String(decoding: oldBytes, as: UTF8.self).contains("failureDiagnostic"))
        XCTAssertNil(try JSONDecoder().decode(NativeChatExecutionRecord.self, from: oldBytes).failureDiagnostic)
        XCTAssertThrowsError(try running.transitioning(status: .cancelled, completedAtMilliseconds: 2, failureDiagnostic: diagnostic))
        for json in [
            #"{"category":"PRIVATE_BODY_TOKEN"}"#,
            #"{"category":"provider-unavailable","message":"PRIVATE_BODY_TOKEN"}"#,
            #"{"category":"provider-unavailable","httpStatus":200}"#,
            #"{"category":"provider-unavailable","httpStatus":null}"#,
            #"{"category":"provider-unavailable","errorBodyType":"json"}"#,
            #"{"category":"provider-unreachable","transport":"PRIVATE_BODY_TOKEN"}"#,
        ] {
            XCTAssertThrowsError(try JSONDecoder().decode(NativeChatFailureDiagnostic.self, from: Data(json.utf8)))
        }
    }

    func test74WSafeFailureDetailsNeverExposeRawBodyOrUnknownTransport() throws {
        func decode(_ fields: String) throws -> NativeRuntimeOutputEnvelope {
            try JSONDecoder().decode(NativeRuntimeOutputEnvelope.self, from: Data(
                "{\"type\":\"failure\",\"requestId\":\"fixture\",\"code\":\"provider-unavailable\",\"message\":\"PRIVATE_BODY\",\(fields)}".utf8))
        }
        let envelope = try decode(#""httpStatus":503,"errorBodyType":"json","providerOutputObserved":false"#)
        let details = try XCTUnwrap(envelope.providerFailure)
        XCTAssertEqual(details.providerOutputObserved, false)
        XCTAssertTrue(details.notice.contains("HTTP 503"))
        XCTAssertTrue(details.notice.contains("error body: json"))
        XCTAssertFalse(details.notice.contains("PRIVATE_BODY"))
        for fields in [#""providerOutputObserved":"false""#, #""providerOutputObserved":null"#,
                       #""transportCode":"PRIVATE_BODY""#, #""httpStatus":503,"errorBodyType":"PRIVATE_BODY""#] {
            XCTAssertThrowsError(try decode(fields))
        }
    }

    func testMalformedStructuredToolCallShowsItsRefusalWithoutProviderPayload() {
        let failure = NativeRuntimeError.runtimeFailure(code: "tool-call-arguments-invalid",
            message: "synthetic private argument body")
        XCTAssertEqual(failure.errorDescription,
            "Fusion refused a tool call because its arguments were invalid. The tool did not run.")
    }

    func testKnownCodesUseNativeActionsAndNeverProviderMessages() throws {
        for (code, guidance) in [
            ("provider-authentication", "API key"), ("provider-request-rejected", "selected model"),
            ("provider-context-exceeded", "context window"),
            ("provider-model-unavailable", "model ID"), ("provider-rate-limited", "Wait briefly"),
            ("provider-unavailable", "server error"), ("provider-unreachable", "network connection"),
            ("provider-secure-connection", "certificate"), ("provider-response-invalid", "model server sent an invalid response"),
            ("provider-output-incomplete", "model server reached its output limit"),
            ("provider-stream-disconnected", "Fusion stopped this turn after losing the connection"),
            ("provider-output-budget-exhausted", "further model calls"),
            ("provider-output-budget-overrun", "model server sent an invalid response"),
            ("tool-call-invalid", "tool-calling")
        ] {
            let message = try XCTUnwrap(NativeRuntimeError.runtimeFailure(code: code, message: "secret-provider-body API key").errorDescription)
            XCTAssertTrue(message.contains(guidance), code)
            XCTAssertFalse(message.contains("secret-provider-body"))
        }
        for code in ["provider-failure", "secret-unknown-code"] {
            XCTAssertEqual(NativeRuntimeError.runtimeFailure(code: code, message: "secret-provider-body").errorDescription,
                           "Fusion stopped this turn because the model request failed.")
        }
    }

    func testRateLimitDelayIsBoundedAndOnlyAcceptedForHTTP429() throws {
        func decode(_ diagnostic: String) throws -> NativeRuntimeOutputEnvelope {
            try JSONDecoder().decode(NativeRuntimeOutputEnvelope.self, from: Data(
                """
                {"type":"failure","requestId":"test","code":"provider-rate-limited","message":"untrusted",\(diagnostic)}
                """.utf8))
        }
        let failure = try decode(#""httpStatus":429,"retryAfterSeconds":90"#)
        XCTAssertTrue(try XCTUnwrap(failure.providerFailure).notice.contains("90 seconds"))
        for invalid in [
            #""httpStatus":429,"retryAfterSeconds":-1"#,
            #""httpStatus":429,"retryAfterSeconds":86401"#,
            #""httpStatus":403,"retryAfterSeconds":1"#,
            #""providerCode":"rate_limit_exceeded","retryAfterSeconds":1"#,
            #""httpStatus":429,"retryAfterSeconds":"90""#,
            #""httpStatus":429,"retryAfterSeconds":null"#,
        ] {
            XCTAssertThrowsError(try decode(invalid), invalid)
        }
    }

    func testProviderContextExceededDiagnosticPresentation() throws {
        let failure = NativeRuntimeError.runtimeFailure(
            code: "provider-context-exceeded",
            message: "This model's maximum context length is 8192 tokens. However, your messages resulted in 10500 tokens."
        )
        let message = try XCTUnwrap(failure.errorDescription)
        XCTAssertEqual(
            message,
            "The request exceeded this model's context window. Reduce the prompt or attached context, or increase the model's configured context limit."
        )
        XCTAssertFalse(message.contains("8192"))
        XCTAssertFalse(message.contains("10500"))
        XCTAssertFalse(message.contains("tokens"))
    }

    func testLengthDiagnosticDoesNotExposeProviderText() throws {
        let failure = NativeRuntimeError.runtimeFailure(code: "provider-output-incomplete",
            message: "synthetic-private-provider-detail output_limit=9999")
        let message = try XCTUnwrap(failure.errorDescription)
        XCTAssertEqual(message,
            "The model server reached its output limit. Continue this response or retry.")
        XCTAssertFalse(message.contains("synthetic-private-provider-detail"))
        XCTAssertFalse(message.contains("9999"))
    }

    func testLengthDiagnosticShowsOnlyBoundedReasoningCountAndKeepsContinue() throws {
        func decode(_ details: String, code: String = "provider-output-incomplete") throws -> NativeRuntimeOutputEnvelope {
            let json = """
            {"type":"failure","requestId":"fixture","code":"\(code)","message":"untrusted",\(details)}
            """
            return try JSONDecoder().decode(NativeRuntimeOutputEnvelope.self, from: Data(json.utf8))
        }
        for (details, explanation) in [
            (#""reasoningTokens":6150"#, "Stopped after 6150 reasoning tokens."),
            (#""reasoningTokens":22,"reasoningTokensEstimated":true"#, "Stopped after about 22 reasoning tokens."),
        ] {
            let envelope = try decode(details)
            let failure = NativeRuntimeError.runtimeFailure(code: try XCTUnwrap(envelope.code),
                message: try XCTUnwrap(envelope.message), provider: try XCTUnwrap(envelope.providerFailure))
            XCTAssertEqual(failure.errorDescription, "The model server reached its output limit. Continue this response or retry. " + explanation)
        }
        for invalid in [
            #""reasoningTokens":0"#,
            #""reasoningTokens":65537"#,
            #""reasoningTokens":1,"reasoningTokensEstimated":null"#,
            #""reasoningTokensEstimated":true"#,
            #""reasoningTokens":1,"httpStatus":400"#,
        ] {
            XCTAssertThrowsError(try decode(invalid), invalid)
        }
        XCTAssertThrowsError(try decode(#""reasoningTokens":1"#, code: "provider-failure"))
    }

    func testTurnOutputBudgetDiagnosticsDoNotClaimMeasuredUseOrHideRecordedActions() {
        let exhausted = NativeRuntimeFailurePresentation.message(code: "provider-output-budget-exhausted")
        XCTAssertTrue(exhausted.hasPrefix("Fusion stopped further model calls"))
        XCTAssertTrue(exhausted.contains("Review recorded actions"))
        XCTAssertFalse(exhausted.contains("used its output budget"))
        let overrun = NativeRuntimeFailurePresentation.message(code: "provider-output-budget-overrun")
        XCTAssertEqual(overrun, "The model server sent an invalid response.")
    }

    func testUnknownAndMaliciousCodesCannotBecomeUIText() {
        let maliciousCodes = [
            "<script>alert(1)</script>",
            "provider-context-exceeded\nmalicious: payload",
            "context_length_exceeded",
            "PROVIDER-CONTEXT-EXCEEDED",
            "provider-context-exceeded-custom",
            "../etc/passwd",
            String(repeating: "A", count: 1000)
        ]
        for code in maliciousCodes {
            let failure = NativeRuntimeError.runtimeFailure(code: code, message: "secret raw prompt/output")
            XCTAssertEqual(
                failure.errorDescription,
                "Fusion stopped this turn because the model request failed."
            )
        }
    }
}
