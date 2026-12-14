import AppKit
import FusionCore
import SwiftUI
import UserNotifications

enum NativeChatNotificationKind: String, Sendable { case reply, approval }
enum NativeChatNotificationPermission: Sendable { case allowed, denied }

enum NativeChatNotificationPreferences {
    static let repliesKey = "fusion.native.notifications.completedReplies"
    static let approvalsKey = "fusion.native.notifications.pendingApprovals"

    static func enabled(_ kind: NativeChatNotificationKind, defaults: UserDefaults = .standard) -> Bool {
        let key = kind == .reply ? repliesKey : approvalsKey
        return defaults.object(forKey: key) as? Bool ?? true
    }
}

struct NativeChatNotificationRequest: Equatable, Sendable {
    let kind: NativeChatNotificationKind
    let ownerID: LocalProfileID
    let threadID: UUID
    let eventID: String
    let title: String
    let body: String
}

@MainActor protocol NativeChatNotificationDelivering {
    func permission() async -> NativeChatNotificationPermission
    func submit(_ request: NativeChatNotificationRequest) async
}

@MainActor final class NativeChatNotificationCoordinator {
    private let center: any NativeChatNotificationDelivering
    private let isActive: () -> Bool
    private let isEnabled: (NativeChatNotificationKind) -> Bool
    private var submitted: Set<String> = []
    private var submittedOrder: [String] = []

    init(center: any NativeChatNotificationDelivering, isActive: @escaping () -> Bool,
         isEnabled: @escaping (NativeChatNotificationKind) -> Bool) {
        self.center = center; self.isActive = isActive; self.isEnabled = isEnabled
    }

    func notify(kind: NativeChatNotificationKind, ownerID: LocalProfileID,
                threadID: UUID, eventID: String,
                stillCurrent: @escaping @MainActor () -> Bool = { true }) async {
        guard !eventID.isEmpty, !isActive(), isEnabled(kind), stillCurrent() else { return }
        guard await center.permission() == .allowed else { return }
        guard !isActive(), isEnabled(kind), stillCurrent() else { return }
        let key = "\(ownerID.rawValue.uuidString)/\(threadID.uuidString)/\(kind.rawValue)/\(eventID)"
        guard submitted.insert(key).inserted else { return }
        submittedOrder.append(key)
        if submittedOrder.count > 128 { submitted.remove(submittedOrder.removeFirst()) }
        let request = NativeChatNotificationRequest(kind: kind, ownerID: ownerID,
            threadID: threadID, eventID: eventID,
            title: kind == .reply ? "Reply complete" : "Approval needed",
            body: kind == .reply ? "A Fusion reply is ready." : "A Fusion action is waiting for your review.")
        await center.submit(request)
    }
}

/// Constructed only by the production FusionMacApp branch. Tests and QA
/// initialize the coordinator with an explicit inert or fake delivery center.
@MainActor final class NativeSystemChatNotificationCenter: NativeChatNotificationDelivering {
    func permission() async -> NativeChatNotificationPermission {
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        return status == .authorized || status == .provisional ? .allowed : .denied
    }

    func submit(_ request: NativeChatNotificationRequest) async {
        let content = UNMutableNotificationContent()
        content.title = request.title
        content.body = request.body
        content.categoryIdentifier = NativeSystemNotificationDelegate.chatCategory
        content.userInfo = ["ownerID": request.ownerID.rawValue.uuidString.lowercased(),
                            "threadID": request.threadID.uuidString.lowercased()]
        let notice = UNNotificationRequest(identifier: UUID().uuidString,
            content: content, trigger: nil)
        try? await UNUserNotificationCenter.current().add(notice)
    }
}

@MainActor final class NativeInertChatNotificationCenter: NativeChatNotificationDelivering {
    func permission() async -> NativeChatNotificationPermission { .denied }
    func submit(_ request: NativeChatNotificationRequest) async {}
}

private struct NativeChatNotificationsKey: EnvironmentKey {
    static let defaultValue: NativeChatNotificationCoordinator? = nil
}

extension EnvironmentValues {
    var chatNotifications: NativeChatNotificationCoordinator? {
        get { self[NativeChatNotificationsKey.self] }
        set { self[NativeChatNotificationsKey.self] = newValue }
    }
}
