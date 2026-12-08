import XCTest
@testable import FusionMac

final class ChatRuntimeContextPresentationTests: XCTestCase {
    func testContextRemainingUsesOnlySelectedKnownLocalModelAndPressureThresholds() throws {
        let policy = try NativeChatContextBudgetPolicy.resolve(
            NativeModelContextCapacity(limit: 32_768, provenance: .manual), purpose: .conversation)
        func accounting(used: Int) -> NativeChatContextAccounting {
            let input = used - policy.outputReserve - policy.framingReserve
            let plan = NativeChatContextPlan(checkpoint: nil, retrievedContext: [], history: [],
                retainedSourceMessageIDs: [], omittedSourceMessageIDs: [],
                measurements: NativeChatContextMeasurements(contents: [String(repeating: "x", count: input * 4)]),
                budget: policy.budget)
            return .planned(plan, dispatch: .init(requestID: "fixture", providerID: "ollama", modelID: "echo"),
                capacityPolicy: policy)
        }
        let amber = try XCTUnwrap(ChatContextRemainingPresentation(accounting: accounting(used: 26_215),
            selectedProvider: .ollama, selectedProviderID: "ollama", selectedModelID: "echo",
            selectedManualLimit: 32_768, selectedAdvertisedLimit: nil))
        XCTAssertEqual(amber.label, "About 19% of the context is left")
        XCTAssertEqual(amber.fractionUsed, 0.81, accuracy: 0.000_001)
        XCTAssertEqual(amber.pressure, .warning)
        let red = try XCTUnwrap(ChatContextRemainingPresentation(accounting: accounting(used: 31_130),
            selectedProvider: .ollama, selectedProviderID: "ollama", selectedModelID: "echo",
            selectedManualLimit: 32_768, selectedAdvertisedLimit: nil))
        XCTAssertEqual(red.pressure, .critical)
        XCTAssertNil(ChatContextRemainingPresentation(accounting: accounting(used: 26_215),
            selectedProvider: .ollama, selectedProviderID: "ollama", selectedModelID: "different",
            selectedManualLimit: 32_768, selectedAdvertisedLimit: nil))
        XCTAssertNil(ChatContextRemainingPresentation(accounting: accounting(used: 26_215),
            selectedProvider: .ollama, selectedProviderID: "different-provider", selectedModelID: "echo",
            selectedManualLimit: 32_768, selectedAdvertisedLimit: nil))
        XCTAssertNil(ChatContextRemainingPresentation(accounting: accounting(used: 26_215),
            selectedProvider: .ollama, selectedProviderID: "ollama", selectedModelID: "echo",
            selectedManualLimit: 16_384, selectedAdvertisedLimit: nil))
        XCTAssertNil(ChatContextRemainingPresentation(accounting: accounting(used: 26_215),
            selectedProvider: .codex, selectedProviderID: "ollama", selectedModelID: "echo",
            selectedManualLimit: 32_768, selectedAdvertisedLimit: nil))
        let fallback = try NativeChatContextBudgetPolicy.resolve(nil)
        let unknown = NativeChatContextAccounting.notPlanned(reason: .projectionMismatch,
            dispatch: .init(requestID: "fixture", providerID: "ollama", modelID: "echo"),
            capacityPolicy: fallback)
        XCTAssertNil(ChatContextRemainingPresentation(accounting: unknown,
            selectedProvider: .ollama, selectedProviderID: "ollama", selectedModelID: "echo",
            selectedManualLimit: nil, selectedAdvertisedLimit: nil))
    }

    func testCompactionMarkerKeepsExactSavedSummaryAndBoundary() throws {
        let boundary = UUID()
        let checkpoint = try NativeChatContextCheckpoint(threadID: UUID(), sourceThreadRevision: 1,
            throughMessageID: boundary, sourceDigest: Data(repeating: 7, count: 32),
            summary: "First line\nExact second line", createdAtMilliseconds: 1)
        let marker = ChatCompactionMarker(checkpoint)
        XCTAssertEqual(marker.throughMessageID, boundary)
        XCTAssertEqual(marker.summary, checkpoint.summary)
    }

    func testCodexUsageRequiresCurrentThreadModelAndConnection() {
        let threadID = UUID()
        let ticket = "fake-ticket"
        let row = NativeSubscriptionDispatchSnapshot(
            identity: .init(requestID: "request", provider: .codex, purpose: .conversation,
                connectionSHA256: NativeSubscriptionEvidenceToken(
                    "fusion.subscription.connection.v1\0" + ticket).utf8SHA256,
                selectedModel: .init("echo"), requestedEffort: .providerDefault),
            serializedModel: .init("wire-echo"), serializedEffort: .providerDefault,
            metadataInconsistent: false, modelWrite: .completedLocally,
            inputWrite: .completedLocally, claudeIgnoredMetadataCount: 0,
            codexContextUsage: .init(lastTotalTokens: 1_234, modelContextWindow: 8_192))
        let group = NativeSubscriptionDispatchGroup(id: UUID(), threadID: threadID,
            selectionGeneration: 7, rows: [row])
        let shown = ChatCodexContextUsagePresentation(group: group, threadID: threadID,
            selectionGeneration: 7, selectedModelID: "echo", selectedConnectionID: ticket)
        XCTAssertTrue(shown?.label.contains("1,234 / 8,192 tokens") == true)
        XCTAssertNil(ChatCodexContextUsagePresentation(group: group, threadID: UUID(),
            selectionGeneration: 7, selectedModelID: "echo", selectedConnectionID: ticket))
        XCTAssertNil(ChatCodexContextUsagePresentation(group: group, threadID: threadID,
            selectionGeneration: 8, selectedModelID: "echo", selectedConnectionID: ticket))
        XCTAssertNil(ChatCodexContextUsagePresentation(group: group, threadID: threadID,
            selectionGeneration: 7, selectedModelID: "different", selectedConnectionID: ticket))
        XCTAssertNil(ChatCodexContextUsagePresentation(group: group, threadID: threadID,
            selectionGeneration: 7, selectedModelID: "echo", selectedConnectionID: "other-ticket"))
        let claude = NativeSubscriptionDispatchSnapshot(
            identity: .init(requestID: "request", provider: .claude, purpose: .conversation,
                connectionSHA256: row.identity.connectionSHA256,
                selectedModel: .init("echo"), requestedEffort: .providerDefault),
            serializedModel: nil, serializedEffort: nil, metadataInconsistent: false,
            modelWrite: .notAttempted, inputWrite: .completedLocally,
            claudeIgnoredMetadataCount: 0, codexContextUsage: row.codexContextUsage)
        let claudeGroup = NativeSubscriptionDispatchGroup(id: UUID(), threadID: threadID,
            selectionGeneration: 7, rows: [claude])
        XCTAssertNil(ChatCodexContextUsagePresentation(group: claudeGroup, threadID: threadID,
            selectionGeneration: 7, selectedModelID: "echo", selectedConnectionID: ticket))
    }

    func testSummarizingReplacesWaitingOnlyForAnActiveRun() throws {
        let progress = try NativeRuntimeContextProgress(
            phase: .summarizing,
            coveredCycles: 3,
            summaryRequests: 2
        )

        let active = ChatRuntimeContextPresentation(
            isRunning: true,
            contextProgress: progress,
            accounting: nil
        )
        XCTAssertEqual(active.progress?.displayText, "Managing context…")
        XCTAssertEqual(
            active.progress?.accessibilityLabel,
            "Managing context. Summarizing 3 earlier completed steps. This is summary request 2."
        )
        XCTAssertNil(ChatRuntimeContextPresentation(
            isRunning: false,
            contextProgress: progress,
            accounting: nil
        ).progress)
    }

    func testReportedZeroRemainsDistinctFromMissingReportedUsage() throws {
        let zero = try NativeRuntimeTokenUsage(inputTokens: 0, outputTokens: 0, totalTokens: 0)
        let reportedCharge = try NativeRuntimeContextCharge(
            reservedInputTokens: 32_768,
            reservedOutputTokens: 1_024,
            reported: zero
        )
        let missingCharge = try NativeRuntimeContextCharge(
            reservedInputTokens: 32_768,
            reservedOutputTokens: 1_024
        )

        let reported = presentation(charges: [reportedCharge], receipt: .confirmed)
        XCTAssertEqual(
            reported.accounting?.displayText,
            "Context summaries · Budget reservation: 32,768 input + 1,024 output tokens · Actual reported tokens: 0 input, 0 output, 0 total"
        )

        let missing = presentation(charges: [missingCharge], receipt: .confirmed)
        XCTAssertEqual(
            missing.accounting?.displayText,
            "Context summaries · Budget reservation: 32,768 input + 1,024 output tokens · Actual reported tokens unavailable"
        )
        XCTAssertEqual(
            presentation(charges: [missingCharge], receipt: .pending).accounting?.displayText,
            "Context summaries · Budget reservation: 32,768 input + 1,024 output tokens · Actual reported tokens unavailable · Summary usage pending"
        )

        let partialUsage = try NativeRuntimeTokenUsage(inputTokens: 0)
        let partialCharge = try NativeRuntimeContextCharge(
            reservedInputTokens: 32_768,
            reservedOutputTokens: 1_024,
            reported: partialUsage
        )
        XCTAssertEqual(
            presentation(charges: [partialCharge], receipt: .confirmed).accounting?.displayText,
            "Context summaries · Budget reservation: 32,768 input + 1,024 output tokens · Actual reported tokens: 0 input, output unavailable, total unavailable"
        )
    }

    func testUnknownReceiptIsVisibleWithoutInventingZeroReservations() {
        let unknown = presentation(charges: [], receipt: .unknown)
        XCTAssertEqual(
            unknown.accounting?.displayText,
            "Context summaries · No budget reservation observed · Actual reported tokens unavailable · Usage may be incomplete"
        )
        XCTAssertFalse(unknown.accounting?.displayText.contains("reservation: 0") == true)

        XCTAssertNil(presentation(charges: [], receipt: .confirmed).accounting)
        XCTAssertEqual(
            presentation(charges: [], receipt: .pending).accounting?.displayText,
            nil
        )
        XCTAssertEqual(
            presentation(charges: [], receipt: .cleanupUnconfirmed).accounting?.displayText,
            "Context summaries · No budget reservation observed · Actual reported tokens unavailable · Context processing stopped before cleanup was confirmed"
        )
    }

    private func presentation(
        charges: [NativeRuntimeContextCharge],
        receipt: NativeRuntimeContextFinalReceipt
    ) -> ChatRuntimeContextPresentation {
        ChatRuntimeContextPresentation(
            isRunning: false,
            contextProgress: nil,
            accounting: .init(
                requestID: "request",
                policy: nil,
                progress: nil,
                charges: charges,
                finalReceipt: receipt,
                isFrozen: true
            )
        )
    }
}
