import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class Native74WNoticePresentationTests: XCTestCase {
    func testComposerStripsHaveDismissControlsWithoutClearingAdmissionReasons() throws {
        let source = try viewSource("ChatPaneView")
        for strip in ["chat.vendorRouteBlocked", "chat.providerCapabilityNotice",
                      "chat.folderMessageLimitWarning", "chat.runtimeCleanupStatus",
                      "chat.composer.attachmentCompatibility"] {
            XCTAssertTrue(source.contains(strip), "Missing existing notice \(strip)")
        }
        XCTAssertTrue(source.contains("NativeDismissibleNoticeStrip(identity:"))
        XCTAssertTrue(source.contains("blockedVendor.chatBannerText"))
        XCTAssertTrue(source.contains("chat.runtimeCleanupPresentation"))
    }

    func testCompactIsHiddenForEmptyOrUnfinishedChat() throws {
        let source = try viewSource("ChatPaneView")
        XCTAssertTrue(source.contains("ChatCompactionEligibility.canOfferManualCompact("))
        XCTAssertTrue(source.contains("if !selectedProvider.isSubscription && selectedThread != nil && (canCompact || chat.compactionStatus != nil)"))
        XCTAssertTrue(source.contains("if canCompact {"))
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let user = try NativeChatMessageRecord(role: .user, content: "Question", createdAt: now)
        let answer = try NativeChatMessageRecord(role: .assistant, content: "Answer", createdAt: now)
        let empty = try NativeChatThreadRecord(createdAt: now, messages: [])
        let unfinished = try NativeChatThreadRecord(createdAt: now, messages: [user])
        let complete = try NativeChatThreadRecord(createdAt: now, messages: [user, answer])
        XCTAssertFalse(ChatCompactionEligibility.hasContent(thread: empty, checkpointMessageID: nil))
        XCTAssertFalse(ChatCompactionEligibility.hasContent(thread: unfinished, checkpointMessageID: nil))
        XCTAssertTrue(ChatCompactionEligibility.hasContent(thread: complete, checkpointMessageID: nil))
        XCTAssertFalse(ChatCompactionEligibility.hasContent(thread: complete, checkpointMessageID: answer.id))
    }

    func test75MCompactRequiresManagedHistoryAtSixtyPercent() {
        XCTAssertFalse(ChatCompactionEligibility.reachedManualThreshold(provider: .litellm, historyTokens: 599, capacity: 1000))
        XCTAssertTrue(ChatCompactionEligibility.reachedManualThreshold(provider: .litellm, historyTokens: 600, capacity: 1000))
        XCTAssertTrue(ChatCompactionEligibility.reachedManualThreshold(provider: .openai, historyTokens: 850, capacity: 1000))
        for provider: NativeLocalProviderKind in [.codex, .claude] {
            XCTAssertFalse(ChatCompactionEligibility.reachedManualThreshold(provider: provider, historyTokens: 1000, capacity: 1000))
        }
        XCTAssertFalse(ChatCompactionEligibility.reachedManualThreshold(provider: .litellm, historyTokens: nil, capacity: 1000))
        XCTAssertFalse(ChatCompactionEligibility.reachedManualThreshold(provider: .litellm, historyTokens: 1000, capacity: nil))
    }

    func test77A2OverBudgetHistoryShowsCompactForCompatibleModels() {
        for provider: NativeLocalProviderKind in [.litellm, .custom, .openai] {
            XCTAssertTrue(ChatCompactionEligibility.reachedManualThreshold(provider: provider,
                historyTokens: 0, capacity: 16_384, historyRequiresPreparation: true))
        }
        XCTAssertFalse(ChatCompactionEligibility.reachedManualThreshold(provider: .codex,
            historyTokens: 0, capacity: 16_384, historyRequiresPreparation: true))
    }

    func testNoticeDismissButtonHasMouseTargetAndExactAccessibilityLabel() throws {
        let source = try viewSource("NativeDismissibleNoticeStrip")
        XCTAssertTrue(source.contains("Image(systemName: \"xmark\")"))
        XCTAssertTrue(source.contains(".frame(width: 24, height: 24)"))
        XCTAssertTrue(source.contains(".accessibilityLabel(\"Dismiss\")"))
    }

    func testReadyUpdateDismissalUsesBuildAndKeepsSettingsRoute() throws {
        let sidebar = try viewSource("SidebarView")
        let popover = try viewSource("NativeUpdateToolbarButton")
        XCTAssertTrue(sidebar.contains("@AppStorage(\"fusion.native.dismissedUpdateBuild\")"))
        XCTAssertTrue(sidebar.contains("ready.build > dismissedUpdateBuild"))
        XCTAssertTrue(sidebar.contains("dismissedUpdateBuild = ready.build"))
        XCTAssertTrue(popover.contains("Button(\"Restart to update\")"))
        XCTAssertTrue(popover.contains(".accessibilityLabel(\"Dismiss\")"))
    }

    func testDismissedConditionReturnsOnlyWhenIdentityChanges() {
        var notice = NativeDismissibleNoticeState()
        notice.dismiss("blocked route")
        XCTAssertFalse(notice.isVisible(for: "blocked route"))
        notice.conditionChanged(to: "new blocked route")
        XCTAssertTrue(notice.isVisible(for: "new blocked route"))
        notice.dismiss("new blocked route")
        notice.conditionChanged(to: "blocked route")
        XCTAssertTrue(notice.isVisible(for: "blocked route"), "A→B→A is a new condition presentation")
    }

    private func viewSource(_ name: String) throws -> String {
        let macOS = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: macOS.appendingPathComponent("Sources/FusionMac/Views/\(name).swift"), encoding: .utf8)
    }
}
