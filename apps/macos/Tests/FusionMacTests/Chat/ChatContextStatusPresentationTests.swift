import Foundation
import XCTest
@testable import FusionMac

final class ChatContextStatusPresentationTests: XCTestCase {
    func testPlannedRequestLabelsOriginAndSeparatesEstimateFromCapacityPolicy() throws {
        let policy = try NativeChatContextBudgetPolicy.resolve(
            NativeModelContextCapacity(limit: 32_768, provenance: .manual)
        )
        let accounting = NativeChatContextAccounting.planned(
            NativeChatContextPlan(
                checkpoint: nil,
                retrievedContext: [],
                history: [],
                retainedSourceMessageIDs: [UUID(), UUID()],
                omittedSourceMessageIDs: [UUID()],
                measurements: NativeChatContextMeasurements(contents: [String(repeating: "a", count: 4_933)]),
                budget: policy.budget
            ),
            dispatch: .init(requestID: "private-request", providerID: "private-provider", modelID: "qwen3.8:27b"),
            capacityPolicy: policy
        )

        let presentation = try XCTUnwrap(ChatContextStatusPresentation(accounting: accounting))
        XCTAssertEqual(
            presentation.displayText,
            "Last request · Model qwen3.8:27b · ~1,234 / 16,384 input tokens"
        )
        XCTAssertEqual(
            presentation.accessibilityLabel,
            "Last request. Originating model qwen3.8:27b. Estimated input 1,234 tokens of an effective 16,384 token budget."
        )
        XCTAssertEqual(presentation.details, [
            .init(label: "Model capacity", value: "32,768 tokens"),
            .init(label: "Capacity source", value: "Manual setting"),
            .init(label: "Context verification", value: "Not verified"),
            .init(label: "Planning input budget", value: "16,384 estimated tokens"),
            .init(label: "Output reserve", value: "2,048 tokens"),
            .init(label: "Framing reserve", value: "2,048 tokens"),
            .init(label: "Model input allowance", value: "28,672 estimated tokens"),
            .init(label: "Conversation messages", value: "2 kept · 1 omitted"),
            .init(label: "Checkpoint", value: "Not used")
        ])
        XCTAssertFalse(presentation.displayText.contains("private-request"))
        XCTAssertFalse(presentation.accessibilityLabel.contains("private-provider"))
    }

    func testProjectionMismatchStatesAccountingIsUnavailableWithoutInventingNumbers() throws {
        let policy = try NativeChatContextBudgetPolicy.resolve(
            NativeModelContextCapacity(limit: 8_192, provenance: .advertised)
        )
        let accounting = NativeChatContextAccounting.notPlanned(
            reason: .projectionMismatch,
            dispatch: .init(requestID: "request", providerID: "ollama", modelID: "local-model"),
            capacityPolicy: policy
        )

        let presentation = try XCTUnwrap(ChatContextStatusPresentation(accounting: accounting))
        XCTAssertEqual(
            presentation.displayText,
            "Last request · Model local-model · Input context not accounted"
        )
        XCTAssertEqual(
            presentation.detailMessage,
            "Fusion used the existing conversation projection without planner accounting."
        )
        XCTAssertTrue(presentation.details.contains(
            .init(label: "Input accounting", value: "Unavailable for this request")
        ))
        XCTAssertFalse(presentation.displayText.contains("8,192"))
        XCTAssertFalse(presentation.displayText.contains("estimated"))
    }

    func testSubscriptionAndUndispatchedRefusalHaveNoLocalStatus() {
        for reason in [
            NativeChatContextAccounting.Unplanned.subscriptionProvider,
            .plannerRefused
        ] {
            let accounting = NativeChatContextAccounting.notPlanned(
                reason: reason,
                dispatch: .init(requestID: "request", providerID: "subscription", modelID: "subscription-model")
            )
            XCTAssertNil(ChatContextStatusPresentation(accounting: accounting))
        }
    }

    func testLongModelIsGraphemeSafelyBoundedAndKeepsDistinguishingSuffix() throws {
        let rawModel = String(repeating: "模", count: 65) + "q4_K_M"
        let policy = try NativeChatContextBudgetPolicy.resolve(nil)
        let accounting = NativeChatContextAccounting.notPlanned(
            reason: .projectionMismatch,
            dispatch: .init(requestID: "request", providerID: "provider", modelID: rawModel),
            capacityPolicy: policy
        )

        let presentation = try XCTUnwrap(ChatContextStatusPresentation(accounting: accounting))
        XCTAssertTrue(presentation.displayText.contains("…"))
        XCTAssertTrue(presentation.displayText.contains("q4_K_M"))
        XCTAssertLessThan(presentation.displayText.utf8.count, 160)
        XCTAssertFalse(presentation.displayText.contains(rawModel))
    }
}
