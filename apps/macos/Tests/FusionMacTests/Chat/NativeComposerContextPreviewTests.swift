import Foundation
import XCTest
@testable import FusionMac

final class NativeComposerContextPreviewTests: XCTestCase {
    func testDraftAndAttachmentsUseOneEstimateWithHistoryAndToolReserve() throws {
        let policy = try NativeChatContextBudgetPolicy.resolve(nil, purpose: .conversation)
        let history = NativeComposerContextPreview.History([
            .init(role: .user, content: "old text"),
            .init(role: .assistant, content: "more")
        ])
        let attachments = try NativeComposerAttachment.admittingProjectText(name: "fixture.txt",
            bytes: Data("attached".utf8), existing: [])
        let preview = NativeComposerContextPreview(prompt: "hi", attachments: attachments, history: history, policy: policy)
        XCTAssertEqual(preview.prompt, 1)
        XCTAssertEqual(preview.attachments, 2)
        XCTAssertEqual(preview.history, 3)
        XCTAssertEqual(preview.toolsAndFraming, policy.framingReserve)
        XCTAssertEqual(preview.estimatedInput, 6 + policy.framingReserve)
        XCTAssertEqual(preview.capacity, policy.capacity.limit)
        XCTAssertFalse(preview.needsCompaction)
    }

    func testPressureUpdatesWithDraftAndUnknownHistoryStaysUnknown() throws {
        let policy = try NativeChatContextBudgetPolicy.resolve(nil, purpose: .conversation)
        let history = NativeComposerContextPreview.History([])
        let longDraft = String(repeating: "q", count: policy.budget.maximumEstimatedInputTokens * 4 + 1)
        XCTAssertTrue(NativeComposerContextPreview(
            prompt: longDraft, attachments: [], history: history, policy: policy).needsCompaction)
        XCTAssertNil(NativeComposerContextPreview(
            prompt: "hi", attachments: [], history: nil, policy: policy).estimatedInput)
        XCTAssertTrue(NativeComposerContextPreview(
            prompt: "hi", attachments: [], history: .init([], requiresPreparation: true),
            policy: nil).needsCompaction)
    }

    func testAutomaticMeansExactProviderRouterID() {
        XCTAssertTrue(NativeProviderAutomaticModel.isSelected(provider: .openrouter, modelID: "openrouter/auto"))
        XCTAssertFalse(NativeProviderAutomaticModel.isSelected(provider: .claude, modelID: "default"))
        XCTAssertFalse(NativeProviderAutomaticModel.isSelected(provider: .custom, modelID: "openrouter/auto"))
        XCTAssertFalse(NativeProviderAutomaticModel.validReportedID("openrouter/auto"))
        XCTAssertFalse(NativeProviderAutomaticModel.validReportedID("model\nother"))
        XCTAssertTrue(NativeProviderAutomaticModel.validReportedID("vendor/model:variant"))
    }
}
