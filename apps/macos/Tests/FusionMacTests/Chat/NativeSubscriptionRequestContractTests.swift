import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeSubscriptionRequestContractTests: XCTestCase {
    func testSummaryFactoryPreservesCapturedSelectionAndSmallerOutputLimit() throws {
        for kind in [NativeLocalProviderKind.codex, .claude] {
            let connection = UUID().uuidString
            let config = NativeModelConfiguration(provider: provider(kind), subscriptionConnectionID: connection,
                reasoningEffort: "low", supportsSubscriptionWorkspaceReads: true,
                supportsSubscriptionWorkspaceMutations: true, supportsSubscriptionWorkspaceCommands: true)
            let request = try NativeSubscriptionRequestContract.summaryRequest(prompt: "Summarize",
                history: [.init(role: .user, content: "source")], configuration: config,
                timeout: .seconds(9), maximumOutputTokens: 256)
            XCTAssertTrue(request.isSubscriptionSummary)
            XCTAssertEqual(request.provider, config.provider)
            XCTAssertEqual(request.subscriptionConnectionID, connection)
            XCTAssertEqual(request.reasoningEffort, "low")
            XCTAssertEqual(request.maximumOutputTokens, 256)
            XCTAssertEqual(request.timeout, .seconds(9))
            XCTAssertNil(request.maximumTurnOutputTokens)
            XCTAssertNil(request.contextPolicy)
            XCTAssertNil(request.inferenceProfile)
            XCTAssertNil(request.workspace)
            XCTAssertNoThrow(try NativeRuntimeWireCodec.preflight(request))
            XCTAssertThrowsError(try NativeRuntimeWireCodec.generate(request))
        }
        XCTAssertEqual(try NativeSubscriptionRequestContract.summaryOutputTokens(requestedLimit: 4096), 1024)
        XCTAssertEqual(try NativeSubscriptionRequestContract.summaryOutputTokens(requestedLimit: 64), 64)
        XCTAssertThrowsError(try NativeSubscriptionRequestContract.summaryOutputTokens(requestedLimit: 63))
    }

    func testPurposeCannotEnterLocalRouteOrRaiseSummaryLimit() throws {
        XCTAssertThrowsError(try NativeRuntimeGenerateRequest(prompt: "Summary", provider: .developerDefault,
            maximumOutputTokens: 1024, subscriptionPurpose: .summary))
        XCTAssertThrowsError(try NativeRuntimeGenerateRequest(prompt: "Summary", provider: provider(.codex),
            maximumOutputTokens: 1025, subscriptionConnectionID: UUID().uuidString, subscriptionPurpose: .summary))
        XCTAssertThrowsError(try NativeRuntimeGenerateRequest(prompt: "Summary", provider: provider(.codex),
            maximumOutputTokens: 1024, inferenceProfile: .contextSummary,
            subscriptionConnectionID: UUID().uuidString, subscriptionPurpose: .summary))
        XCTAssertThrowsError(try NativeRuntimeGenerateRequest(prompt: "Summary", provider: provider(.claude),
            maximumOutputTokens: 1024, maximumTurnOutputTokens: 8192,
            subscriptionConnectionID: UUID().uuidString, subscriptionPurpose: .summary))
    }

    func testOrdinaryLimitsAndLocalWireRemainUnchanged() throws {
        let local = try NativeRuntimeGenerateRequest(prompt: "Local", provider: .developerDefault,
            maximumOutputTokens: 512, maximumTurnOutputTokens: 2048)
        XCTAssertFalse(local.isSubscriptionSummary)
        XCTAssertEqual(local.maximumOutputTokens, 512)
        XCTAssertEqual(local.maximumTurnOutputTokens, 2048)
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: NativeRuntimeWireCodec.generate(local)) as? [String: Any])
        XCTAssertNil(wire["subscriptionPurpose"])
        for kind in [NativeLocalProviderKind.codex, .claude] {
            let ordinary = try NativeRuntimeGenerateRequest(prompt: "Ordinary", provider: provider(kind),
                subscriptionConnectionID: UUID().uuidString)
            XCTAssertFalse(ordinary.isSubscriptionSummary)
            XCTAssertNil(ordinary.subscriptionPurpose)
            XCTAssertEqual(ordinary.maximumOutputTokens, 2048)
        }
    }

    func testReceiptProofIsRequestBoundAndRejectsAlteredOrMissingFacts() throws {
        let history = [NativeChatHistoryMessage(role: .assistant, content: "Lossy orientation"),
                       .init(role: .assistant, content: "Native facts: action completed; delivery pending.")]
        let expectation = NativeRuntimeCriticalStateExpectation(version: 1, historyIndex: 1, receiptCount: 1)
        let purpose = try NativeSubscriptionRequestContract.folderPurpose(
            requestID: "owned-request", history: history, expectation: expectation)
        XCTAssertNoThrow(try request(history: history, purpose: purpose))
        XCTAssertThrowsError(try request(id: "other-request", history: history, purpose: purpose))
        XCTAssertThrowsError(try request(history: Array(history.prefix(1)), purpose: purpose))
        var altered = history
        altered[1] = .init(role: .assistant, content: "Native facts: action cancelled.")
        XCTAssertThrowsError(try request(history: altered, purpose: purpose))
        altered[1] = .init(role: .user, content: history[1].content)
        XCTAssertThrowsError(try request(history: altered, purpose: purpose))
        XCTAssertThrowsError(try request(history: history + [history[1]], purpose: purpose))
        XCTAssertThrowsError(try request(prompt: history[1].content, history: history, purpose: purpose))
        altered = history
        altered[0] = .init(role: .assistant, content: "Substituted lossy orientation")
        XCTAssertThrowsError(try request(history: altered, purpose: purpose))
    }

    func testSerializedEvidenceUsesExactBytesAndStoredTrimmedPromptOnce() throws {
        let history = [NativeChatHistoryMessage(role: .user, content: "caf\u{e9}"),
                       .init(role: .assistant, content: "answer")]
        let request = try NativeRuntimeGenerateRequest(prompt: "  next\n", history: history,
            provider: provider(.codex), subscriptionConnectionID: UUID().uuidString)
        XCTAssertNoThrow(try NativeSubscriptionRequestContract.validateSerializedConversation(request,
            history: history, prompt: "next"))
        XCTAssertThrowsError(try NativeSubscriptionRequestContract.validateSerializedConversation(request,
            history: history, prompt: "  next\n"))
        XCTAssertThrowsError(try NativeSubscriptionRequestContract.validateSerializedConversation(request,
            history: history + [.init(role: .user, content: "next")], prompt: "next"))
        XCTAssertThrowsError(try NativeSubscriptionRequestContract.validateSerializedConversation(request,
            history: Array(history.reversed()), prompt: "next"))
        var normalized = history
        normalized[0] = .init(role: .user, content: "cafe\u{301}")
        XCTAssertEqual(normalized[0].content, history[0].content)
        XCTAssertThrowsError(try NativeSubscriptionRequestContract.validateSerializedConversation(request,
            history: normalized, prompt: "next"))
    }

    func testExistingLargeCheckpointIsNotRejectedByNewSummaryOutputLimit() throws {
        let history = [NativeChatHistoryMessage(role: .assistant, content: String(repeating: "s", count: 9000))]
        let purpose = try NativeSubscriptionRequestContract.folderPurpose(requestID: "owned-request", history: history)
        let request = try request(history: history, purpose: purpose)
        XCTAssertFalse(request.isSubscriptionSummary)
        XCTAssertNoThrow(try NativeRuntimeWireCodec.preflight(request))
        XCTAssertNoThrow(try NativeSubscriptionRequestContract.validateSerializedConversation(request,
            history: history, prompt: request.prompt))
        XCTAssertThrowsError(try self.request(history: [.init(role: .assistant, content: "Substituted summary")],
            purpose: purpose))
    }

    func testSubscriptionPresentationDoesNotClaimProviderCapacityOrHTTPWitness() throws {
        let history = [NativeChatHistoryMessage(role: .assistant, content: "Prior summary")]
        let plan = NativeChatContextPlan(checkpoint: nil, retrievedContext: [], history: history,
            retainedSourceMessageIDs: [], omittedSourceMessageIDs: [],
            measurements: .init(contents: history.map(\.content)), injectedMessageCount: 1, budget: .nativeDefault)
        let purpose = try NativeSubscriptionRequestContract.folderPurpose(requestID: "owned-request", history: history)
        let accounting = NativeChatContextAccounting.planned(plan,
            dispatch: .init(requestID: "owned-request", providerID: "codex", modelID: "fixture"))
            .recordingSubscriptionPreparation(admissions: 2, purpose: purpose)
        let presentation = try XCTUnwrap(ChatContextStatusPresentation(accounting: accounting))
        XCTAssertEqual(presentation.details.first { $0.label == "Budget source" }?.value, "Fusion application envelope")
        XCTAssertEqual(presentation.details.first { $0.label == "Provider context window" }?.value, "Unknown")
        XCTAssertEqual(presentation.details.first { $0.label == "Summary preparation" }?.value, "2 native preparations attempted")
        XCTAssertFalse(presentation.details.contains { $0.value == "HTTP transport responded" })
        XCTAssertTrue(presentation.detailMessage?.contains("provider context window") == true)
    }

    func testNewSubscriptionSummaryOutputBoundDoesNotChangeLocalAccumulator() throws {
        let text = String(repeating: "x", count: 8193)
        var subscription = NativeChatSummaryResponseAccumulator(maximumBytes: NativeSubscriptionRequestContract.maximumSummaryOutputBytes)
        XCTAssertThrowsError(try subscription.accept(.completed(text: text, finishReason: "stop", usage: nil)))
        XCTAssertThrowsError(try subscription.finishVerified())
        var local = NativeChatSummaryResponseAccumulator()
        try local.accept(.completed(text: text, finishReason: "stop", usage: nil))
        XCTAssertEqual(try local.finishVerified().text, text)
    }

    private func provider(_ kind: NativeLocalProviderKind) -> NativeLocalModelProvider {
        .init(kind: kind, providerId: kind.rawValue, modelId: "fixture", baseUrl: "")
    }

    private func request(id: String = "owned-request", prompt: String = "Next",
                         history: [NativeChatHistoryMessage], purpose: NativeSubscriptionRequestPurpose) throws
        -> NativeRuntimeGenerateRequest {
        try .init(requestID: id, prompt: prompt, history: history, provider: provider(.codex),
            subscriptionConnectionID: UUID().uuidString, subscriptionPurpose: purpose)
    }
}
