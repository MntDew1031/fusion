import XCTest
@testable import FusionMac

final class SidebarAccountStatusPresentationTests: XCTestCase {
    func testCodexOnlyConnectionIsShownWithoutFusionAccount() {
        let presentation = SidebarAccountStatusPresentation(fusionAccountName: nil,
            codexIsConnected: true, codexIsConnecting: false,
            claudeIsConnected: false, claudeIsConnecting: false)

        XCTAssertEqual(presentation.accountText, "Local workspace")
        XCTAssertEqual(presentation.subscriptionText, "Codex connected")
        XCTAssertEqual(presentation.subscriptionAccessibilityLabel, "Codex subscription connected")
    }

    func testClaudeOnlyConnectionKeepsFusionIdentitySeparate() {
        let presentation = SidebarAccountStatusPresentation(fusionAccountName: "Taylor",
            codexIsConnected: false, codexIsConnecting: false,
            claudeIsConnected: true, claudeIsConnecting: false)

        XCTAssertEqual(presentation.accountText, "Fusion account · Taylor")
        XCTAssertEqual(presentation.accountAccessibilityLabel, "Fusion account: Taylor")
        XCTAssertEqual(presentation.subscriptionText, "Claude connected")
    }

    func testBothConnectedSubscriptionsAreNamed() {
        let presentation = SidebarAccountStatusPresentation(fusionAccountName: nil,
            codexIsConnected: true, codexIsConnecting: false,
            claudeIsConnected: true, claudeIsConnecting: false)

        XCTAssertEqual(presentation.subscriptionText, "Codex connected · Claude connected")
        XCTAssertEqual(presentation.subscriptionAccessibilityLabel,
                       "Codex subscription connected; Claude subscription connected")
    }

    func testConnectingAndDisconnectedStatesAreNeutralAndDistinct() {
        let connecting = SidebarAccountStatusPresentation(fusionAccountName: nil,
            codexIsConnected: false, codexIsConnecting: true,
            claudeIsConnected: false, claudeIsConnecting: false)
        let disconnected = SidebarAccountStatusPresentation(fusionAccountName: nil,
            codexIsConnected: false, codexIsConnecting: false,
            claudeIsConnected: false, claudeIsConnecting: false)

        XCTAssertEqual(connecting.subscriptionText, "Codex connecting…")
        XCTAssertEqual(connecting.subscriptionAccessibilityLabel, "Codex subscription connecting")
        XCTAssertEqual(disconnected.accountText, "Local workspace")
        XCTAssertEqual(disconnected.subscriptionText, "No subscriptions connected")
        XCTAssertFalse(disconnected.subscriptionText.localizedCaseInsensitiveContains("unavailable"))
        XCTAssertTrue(connecting.isConnecting)
        XCTAssertFalse(connecting.needsAttention)
        XCTAssertFalse(disconnected.isConnecting)
        XCTAssertFalse(disconnected.needsAttention)
    }

    func testFailedSubscriptionRemainsVisibleAlongsideConnectedSibling() {
        let presentation = SidebarAccountStatusPresentation(fusionAccountName: nil,
            codexIsConnected: false, codexIsConnecting: false,
            claudeIsConnected: true, claudeIsConnecting: false, codexHasFailed: true)
        XCTAssertTrue(presentation.needsAttention)
        XCTAssertFalse(presentation.isConnecting)
        XCTAssertEqual(presentation.subscriptionText, "Codex needs attention · Claude connected")
        XCTAssertEqual(presentation.subscriptionAccessibilityLabel,
                       "Codex subscription needs attention; Claude subscription connected")
    }

    func testFusionAccountProblemDoesNotClaimLocalModelFailure() {
        let presentation = SidebarAccountStatusPresentation(fusionAccountName: "Taylor",
            codexIsConnected: false, codexIsConnecting: false,
            claudeIsConnected: false, claudeIsConnecting: false, fusionNeedsAttention: true)
        XCTAssertTrue(presentation.needsAttention)
        XCTAssertEqual(presentation.accountText, "Fusion account · Taylor")
        XCTAssertEqual(presentation.subscriptionText, "No subscriptions connected")
    }

    func testFailureAndConnectingCanCoexistWithoutHidingEither() {
        let presentation = SidebarAccountStatusPresentation(fusionAccountName: nil,
            codexIsConnected: false, codexIsConnecting: true,
            claudeIsConnected: false, claudeIsConnecting: false, claudeHasFailed: true)
        XCTAssertTrue(presentation.needsAttention)
        XCTAssertTrue(presentation.isConnecting)
        XCTAssertEqual(presentation.subscriptionText, "Codex connecting… · Claude needs attention")
    }
}
