import Foundation
import XCTest
@testable import FusionMac

final class NativeSubscriptionDispatchEvidenceTests: XCTestCase {
    func testIgnoredClaudeMetadataReachesExistingEvidencePanelWithoutValues() throws {
        let record = try XCTUnwrap(NativeSubscriptionDispatchRecord.capture(input(.claude, effort: "low")))
        var diagnostic = NativeClaudeWorkspaceDiagnostic.IgnoredMetadata()
        diagnostic.observe(try NativeSubscriptionStrictJSON.objectFields(Data(#"{"input_transformations":[],"future":{"PRIVATE-VALUE":"PRIVATE-CREDENTIAL"}}"#.utf8)))
        record.observeClaudeIgnoredMetadata(diagnostic.frameCount)
        let group = NativeSubscriptionDispatchGroup(id: UUID(), threadID: UUID(), selectionGeneration: 1, rows: [record.snapshot])
        let presentation = try XCTUnwrap(ChatContextStatusPresentation(accounting: nil, subscriptionDispatch: group))
        let row = try XCTUnwrap(presentation.details.first { $0.label == "Conversation · Ignored Claude metadata (bounded)" })
        XCTAssertEqual(row.value, "2")
        for value in ["PRIVATE-VALUE", "PRIVATE-CREDENTIAL", "PRIVATE_PROMPT", "PRIVATE_HISTORY"] {
            XCTAssertFalse(String(reflecting: record.snapshot).contains(value))
            XCTAssertFalse(String(reflecting: presentation).contains(value))
        }
        XCTAssertEqual(record.snapshot.inputWrite, .notAttempted)
        XCTAssertNil(record.snapshot.serializedModel)
        XCTAssertFalse(record.snapshot.metadataInconsistent)
    }

    func testActualClaudeArgumentsDistinguishExplicitAndDefaultEffort() throws {
        for effort: String? in [nil, "low", "high"] {
            let request = try input(.claude, effort: effort)
            let record = try XCTUnwrap(NativeSubscriptionDispatchRecord.capture(request))
            let args = try NativeClaudeAccountClient.textArguments(settings: URL(fileURLWithPath: "/unused/private-settings"),
                model: request.provider.modelId, reasoningEffort: effort)
            record.observeClaudeArguments(args)
            XCTAssertEqual(record.snapshot.serializedModel, .init("default"))
            XCTAssertEqual(record.snapshot.serializedEffort, .init(effort))
            XCTAssertFalse(record.snapshot.metadataInconsistent)
            XCTAssertEqual(record.snapshot.inputWrite, .notAttempted)
        }
    }

    func testActualCodexSerializationKeepsSelectedModelSeparateFromWireSlug() throws {
        for effort: String? in [nil, "low", "high"] {
            let record = try XCTUnwrap(NativeSubscriptionDispatchRecord.capture(input(.codex, effort: effort)))
            record.observeCodexFrame(try NativeCodexProtocol.Request.textThread(model: "wire-model").envelope(id: 1))
            XCTAssertNil(record.snapshot.serializedEffort)
            record.observeCodexFrame(try NativeCodexProtocol.Request.textTurn(threadID: "thread-one", prompt: "PRIVATE_PROMPT", reasoningEffort: effort).envelope(id: 2))
            XCTAssertEqual(record.snapshot.identity.selectedModel, .init("selected-model"))
            XCTAssertEqual(record.snapshot.serializedModel, .init("wire-model"))
            XCTAssertEqual(record.snapshot.serializedEffort, .init(effort))
            XCTAssertFalse(record.snapshot.metadataInconsistent)
            XCTAssertFalse(String(reflecting: record.snapshot).contains("PRIVATE_PROMPT"))
        }
    }

    func testAmbiguousAndDuplicateTelemetryNeverThrowsOrClaimsMatchingMetadata() throws {
        let record = try XCTUnwrap(NativeSubscriptionDispatchRecord.capture(input(.claude, effort: "low")))
        record.observeClaudeArguments(["--model", "default", "--model", "opus", "--effort", "low"])
        XCTAssertTrue(record.snapshot.metadataInconsistent)
        XCTAssertNil(record.snapshot.serializedModel)
        let mismatch = try XCTUnwrap(NativeSubscriptionDispatchRecord.capture(input(.codex, effort: "low")))
        mismatch.observeCodexFrame(try NativeCodexProtocol.Request.textTurn(threadID: "t", prompt: "x", reasoningEffort: "high").envelope(id: 1))
        XCTAssertTrue(mismatch.snapshot.metadataInconsistent)
        mismatch.observeCodexFrame(try NativeCodexProtocol.Request.textTurn(threadID: "t", prompt: "x", reasoningEffort: "low").envelope(id: 2))
        XCTAssertTrue(mismatch.snapshot.metadataInconsistent)
    }

    func testWriteDispositionsNeverInferBytesOrBackendReceipt() throws {
        let record = try XCTUnwrap(NativeSubscriptionDispatchRecord.capture(input(.codex, effort: nil)))
        XCTAssertEqual(record.snapshot.inputWrite, .notAttempted)
        record.willWrite(.model); record.didWrite(.model)
        XCTAssertEqual(record.snapshot.modelWrite, .completedLocally)
        XCTAssertEqual(record.snapshot.inputWrite, .notAttempted)
        record.willWrite(.input)
        XCTAssertEqual(record.snapshot.inputWrite, .attemptedOutcomeUnknown)
        record.didWrite(.input)
        XCTAssertEqual(record.snapshot.inputWrite, .completedLocally)
        XCTAssertTrue(record.snapshot.inputWrite.label.contains("backend receipt not established"))
    }

    func testCodexLastTurnUsageNeedsExactBoundIDsAndCompletedLocalWrites() throws {
        let record = try XCTUnwrap(NativeSubscriptionDispatchRecord.capture(input(.codex, effort: nil)))
        let notice = try codexUsageFrame(thread: "thread-one", turn: "turn-one", last: 30, total: 80, window: 100)
        record.observeCodexUsage(notice, threadID: "thread-one", turnID: "turn-one")
        XCTAssertNil(record.snapshot.codexContextUsage)
        record.observeCodexFrame(try NativeCodexProtocol.Request.textThread(model: "wire-model").envelope(id: 1))
        record.observeCodexFrame(try NativeCodexProtocol.Request.textTurn(threadID: "thread-one", prompt: "PRIVATE_PROMPT").envelope(id: 2))
        record.willWrite(.model); record.didWrite(.model)
        record.willWrite(.input); record.didWrite(.input)
        record.observeCodexUsage(notice, threadID: "foreign-thread", turnID: "turn-one")
        record.observeCodexUsage(notice, threadID: "thread-one", turnID: "foreign-turn")
        XCTAssertNil(record.snapshot.codexContextUsage)
        record.observeCodexUsage(notice, threadID: "thread-one", turnID: "turn-one")
        XCTAssertEqual(record.snapshot.codexContextUsage,
                       NativeCodexContextUsage(lastTotalTokens: 30, modelContextWindow: 100))
        XCTAssertFalse(String(reflecting: record.snapshot).contains("PRIVATE_PROMPT"))
    }

    func testCodexUsageRejectsBooleanFractionAndCumulativeAsOccupancy() throws {
        let invalid: [(Any, Any, Any)] = [
            (true, 80, 100), (1.5, 80, 100), (-1, 80, 100),
            (101, 101, 100), (30, 20, 100), (30, 80, 0), (30, 80, 1_000_000_001)
        ]
        for (last, total, window) in invalid {
            XCTAssertNil(NativeCodexContextUsage.decode(
                try codexUsageFrame(thread: "t", turn: "u", last: last, total: total, window: window),
                threadID: "t", turnID: "u"))
        }
        let accepted = try XCTUnwrap(NativeCodexContextUsage.decode(
            codexUsageFrame(thread: "t", turn: "u", last: 30, total: 80, window: 100),
            threadID: "t", turnID: "u"))
        XCTAssertEqual(accepted.lastTotalTokens, 30, "cumulative total is not the last turn")
        var extra = try XCTUnwrap(JSONSerialization.jsonObject(with:
            codexUsageFrame(thread: "t", turn: "u", last: 30, total: 80, window: 100)) as? [String: Any])
        var params = try XCTUnwrap(extra["params"] as? [String: Any])
        params["unverified"] = 1
        extra["params"] = params
        XCTAssertNil(NativeCodexContextUsage.decode(
            try JSONSerialization.data(withJSONObject: extra), threadID: "t", turnID: "u"))
    }

    func testExactUnicodeAndConnectionHashesDoNotRetainUnsafeDisplayOrRequestPayload() throws {
        XCTAssertNotEqual(NativeSubscriptionEvidenceToken("é").utf8SHA256, NativeSubscriptionEvidenceToken("e\u{301}").utf8SHA256)
        XCTAssertNil(NativeSubscriptionEvidenceToken("https://secret.invalid/token").display)
        XCTAssertNil(NativeSubscriptionEvidenceToken("high\nInjected").display)
        let request = try input(.claude, effort: "low")
        let identity = try XCTUnwrap(NativeSubscriptionDispatchIdentity.capture(request))
        XCTAssertNotEqual(identity.connectionSHA256, NativeSubscriptionEvidenceToken(try XCTUnwrap(request.subscriptionConnectionID)).utf8SHA256)
        let snapshot = NativeSubscriptionDispatchRecord(identity: identity).snapshot
        let rendered = String(reflecting: snapshot)
        for value in ["PRIVATE_PROMPT", "PRIVATE_HISTORY", try XCTUnwrap(request.subscriptionConnectionID)] { XCTAssertFalse(rendered.contains(value)) }
    }

    func testASCIIOnlyDisplayRejectsCanonicalKelvinEquivalent() {
        XCTAssertEqual(NativeSubscriptionEvidenceToken("K").display, "K")
        XCTAssertNil(NativeSubscriptionEvidenceToken("\u{212A}").display)
        XCTAssertNotEqual(NativeSubscriptionEvidenceToken("K").utf8SHA256,
                          NativeSubscriptionEvidenceToken("\u{212A}").utf8SHA256)
    }

    func testPlannedSubscriptionHeaderDoesNotExposeUnsafeModel() throws {
        for model in ["/private/model-path", "https://host/model"] {
            let policy = try NativeChatContextBudgetPolicy.resolve(nil)
            let accounting = NativeChatContextAccounting.planned(
                NativeChatContextPlan(checkpoint: nil, retrievedContext: [], history: [],
                    retainedSourceMessageIDs: [], omittedSourceMessageIDs: [],
                    measurements: NativeChatContextMeasurements(contents: ["Fixture"]), budget: policy.budget),
                dispatch: .init(requestID: "fixture", providerID: "subscription", modelID: model),
                capacityPolicy: policy)
            let snapshot = NativeSubscriptionDispatchRecord(identity: .init(requestID: "fixture", provider: .codex,
                purpose: .conversation, connectionSHA256: nil, selectedModel: .init(model),
                requestedEffort: .providerDefault)).snapshot
            let group = NativeSubscriptionDispatchGroup(id: UUID(), threadID: UUID(), selectionGeneration: 1,
                rows: [snapshot])
            let presentation = try XCTUnwrap(ChatContextStatusPresentation(accounting: accounting, subscriptionDispatch: group))
            XCTAssertEqual(presentation.displayText, "Last request · Subscription request evidence")
            XCTAssertFalse(presentation.accessibilityLabel.contains(model))
            XCTAssertFalse(String(reflecting: presentation).contains(model))
            XCTAssertTrue(presentation.details.contains { $0.label == "Planning input budget" })
            XCTAssertTrue(presentation.details.contains { $0.label == "Conversation · Selected model" && $0.value == NativeSubscriptionEvidenceToken(model).label })
        }
    }

    func testUnplannedSubscriptionDetailsShowUnavailableAndKeepBackendUnknown() throws {
        let snapshot = try XCTUnwrap(NativeSubscriptionDispatchRecord.capture(input(.claude, effort: "high"))).snapshot
        let group = NativeSubscriptionDispatchGroup(id: UUID(), threadID: UUID(), selectionGeneration: 1,
            rows: [snapshot], summaryAdmissions: 2)
        let presentation = try XCTUnwrap(ChatContextStatusPresentation(accounting: nil, subscriptionDispatch: group))
        XCTAssertTrue(presentation.details.contains { $0.label == "Backend-applied reasoning" && $0.value == "Unknown" })
        XCTAssertTrue(presentation.details.contains { $0.label == "Conversation · Serialized reasoning" && $0.value == "Unavailable" })
        XCTAssertTrue(presentation.details.contains { $0.label == "Conversation · Requested reasoning" && $0.value == "high" })
        XCTAssertTrue(presentation.details.contains { $0.label == "Summary dispatch evidence unavailable" && $0.value.hasPrefix("2 ") })
    }

    func testSubscriptionSnapshotDoesNotManufactureHTTPWitnessOrSettlement() throws {
        let snapshot = try XCTUnwrap(NativeSubscriptionDispatchRecord.capture(input(.codex, effort: nil))).snapshot.accounting
        XCTAssertNil(snapshot.requestWitness)
        XCTAssertNil(snapshot.expectedCriticalReceipts)
        XCTAssertNil(snapshot.policy)
        XCTAssertEqual(snapshot.finalReceipt, .notRequested)
    }

    func testMaximumPreparationGroupPreservesEveryRowForScrollableDetails() throws {
        let base = try XCTUnwrap(NativeSubscriptionDispatchIdentity.capture(input(.codex, effort: "high")))
        let snapshots = (0..<5).map { index in
            NativeSubscriptionDispatchRecord(identity: .init(requestID: UUID().uuidString, provider: .codex,
                purpose: index < 4 ? .archiveSummary : .conversation, connectionSHA256: base.connectionSHA256,
                selectedModel: base.selectedModel, requestedEffort: base.requestedEffort)).snapshot
        }
        let group = NativeSubscriptionDispatchGroup(id: UUID(), threadID: UUID(), selectionGeneration: 1,
            rows: snapshots, summaryAdmissions: 4)
        let presentation = try XCTUnwrap(ChatContextStatusPresentation(accounting: nil, subscriptionDispatch: group))
        XCTAssertEqual(presentation.details.filter { $0.label.hasSuffix(" · Input child write") }.count, 5)
        XCTAssertEqual(Set(presentation.details.map(\.id)).count, presentation.details.count)
        XCTAssertTrue(presentation.details.contains { $0.label == "Summary 4 · Requested reasoning" })
        XCTAssertTrue(presentation.details.contains { $0.label == "Conversation · Input child write" })
        XCTAssertTrue(presentation.details.contains { $0.label == "Backend-applied reasoning" && $0.value == "Unknown" })
    }

    private func input(_ kind: NativeLocalProviderKind, effort: String?) throws -> NativeRuntimeGenerateRequest {
        try .init(prompt: "PRIVATE_PROMPT", history: [.init(role: .user, content: "PRIVATE_HISTORY")],
            provider: .init(kind: kind, providerId: kind.rawValue, modelId: kind == .claude ? "default" : "selected-model", baseUrl: ""),
            subscriptionConnectionID: "11111111-1111-4111-8111-111111111111", reasoningEffort: effort)
    }

    private func codexUsageFrame(thread: String, turn: String, last: Any, total: Any, window: Any) throws -> Data {
        func counts(_ amount: Any) -> [String: Any] {
            ["totalTokens": amount, "inputTokens": 1, "cachedInputTokens": 0,
             "cacheWriteInputTokens": 0, "outputTokens": 2, "reasoningOutputTokens": 0]
        }
        return try JSONSerialization.data(withJSONObject: [
            "method": "thread/tokenUsage/updated",
            "params": ["threadId": thread, "turnId": turn,
                       "tokenUsage": ["total": counts(total), "last": counts(last),
                                      "modelContextWindow": window]]
        ])
    }
}
