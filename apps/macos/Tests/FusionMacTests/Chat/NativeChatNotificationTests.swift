import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor final class NativeChatNotificationTests: XCTestCase {
    private final class FakeCenter: NativeChatNotificationDelivering {
        var status: NativeChatNotificationPermission = .allowed
        var submitted: [NativeChatNotificationRequest] = []
        var permissionRead: (() -> Void)?
        func permission() async -> NativeChatNotificationPermission { permissionRead?(); return status }
        func submit(_ request: NativeChatNotificationRequest) async { submitted.append(request) }
    }

    func testInactiveAuthorizedReplyAndApprovalUseGenericBodiesAndExactRoute() async {
        let center = FakeCenter()
        let owner = LocalProfileID(UUID())
        let thread = UUID()
        let notifications = NativeChatNotificationCoordinator(center: center,
            isActive: { false }, isEnabled: { _ in true })
        await notifications.notify(kind: .reply, ownerID: owner, threadID: thread, eventID: "turn-1")
        await notifications.notify(kind: .approval, ownerID: owner, threadID: thread, eventID: "review-1")
        XCTAssertEqual(center.submitted.map(\.kind), [.reply, .approval])
        XCTAssertTrue(center.submitted.allSatisfy { $0.ownerID == owner && $0.threadID == thread })
        XCTAssertTrue(center.submitted.allSatisfy { !$0.body.contains("turn-1") && !$0.body.contains(owner.rawValue.uuidString) })
    }

    func testInactivePermissionAndTogglesAreRecheckedAfterAsyncStatus() async {
        let center = FakeCenter()
        let owner = LocalProfileID(UUID()), thread = UUID()
        var active = true, replies = true, approvals = true
        let notifications = NativeChatNotificationCoordinator(center: center,
            isActive: { active }, isEnabled: { $0 == .reply ? replies : approvals })
        await notifications.notify(kind: .reply, ownerID: owner, threadID: thread, eventID: "active")
        active = false; center.status = .denied
        await notifications.notify(kind: .reply, ownerID: owner, threadID: thread, eventID: "denied")
        center.status = .allowed; replies = false
        await notifications.notify(kind: .reply, ownerID: owner, threadID: thread, eventID: "disabled")
        replies = true; approvals = false
        await notifications.notify(kind: .approval, ownerID: owner, threadID: thread, eventID: "approval-disabled")
        approvals = true
        center.permissionRead = { active = true }
        await notifications.notify(kind: .approval, ownerID: owner, threadID: thread, eventID: "became-active")
        XCTAssertTrue(center.submitted.isEmpty)
    }

    func testDuplicateAndResolvedApprovalAreNotSubmitted() async {
        let center = FakeCenter()
        let owner = LocalProfileID(UUID()), thread = UUID()
        var pending = true
        let notifications = NativeChatNotificationCoordinator(center: center,
            isActive: { false }, isEnabled: { _ in true })
        await notifications.notify(kind: .approval, ownerID: owner, threadID: thread,
            eventID: "review", stillCurrent: { pending })
        await notifications.notify(kind: .approval, ownerID: owner, threadID: thread,
            eventID: "review", stillCurrent: { pending })
        pending = false
        await notifications.notify(kind: .approval, ownerID: owner, threadID: thread,
            eventID: "resolved", stillCurrent: { pending })
        XCTAssertEqual(center.submitted.map(\.eventID), ["review"])
    }

    func testClosedWindowTapRequestsOneReopenAndBrowserForegroundRemainsVisible() {
        let owner = LocalProfileID(UUID()), thread = UUID()
        var opened = 0, activated = 0
        let router = NativeSettingsWorkspaceRouter(
            activateForNotification: { activated += 1 },
            openWorkspaceForNotification: { opened += 1 })
        router.openNotificationChat(ownerID: owner, threadID: thread, currentOwnerID: owner)
        router.retryPendingNotificationChat(currentOwnerID: owner)
        XCTAssertEqual(opened, 1)
        XCTAssertEqual(activated, 1)
        XCTAssertTrue(NativeSystemNotificationDelegate.foregroundOptions(for: "fusion.chat").isEmpty)
        XCTAssertEqual(NativeSystemNotificationDelegate.foregroundOptions(for: "fusion.browser"), [.banner, .list])
        XCTAssertEqual(NativeSystemNotificationDelegate.foregroundOptions(for: "unknown"), [.banner, .list])
    }
}
