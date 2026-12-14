import AppKit
import Foundation
import FusionCore
import UserNotifications
import WebKit

/// The public WebKit message API mediates the page's local Notification API.
/// This does not implement Web Push, icons or attachments.
@MainActor
final class BrowserNotificationBridge: NSObject, WKScriptMessageHandlerWithReply {
    static let handlerName = "fusionNotification"
    private weak var session: LocalPreviewSession?
    private var allowedOrigin: String?
    private var pending: [UUID: (NSAlert, (Any?, String?) -> Void)] = [:]
    private var recentDeliveries: [Date] = []

    init(session: LocalPreviewSession) { self.session = session }

    func install(on controller: WKUserContentController) {
        let script = WKUserScript(source: Self.pageScript, injectionTime: .atDocumentStart,
                                  forMainFrameOnly: true, in: .page)
        controller.addUserScript(script)
        controller.addScriptMessageHandler(self, contentWorld: .page, name: Self.handlerName)
    }

    func remove(from controller: WKUserContentController) {
        cancelPending()
        allowedOrigin = nil
        controller.removeScriptMessageHandler(forName: Self.handlerName, contentWorld: .page)
    }

    func cancelPending() {
        let waiting = pending
        pending.removeAll()
        for (_, (alert, reply)) in waiting {
            alert.window.sheetParent?.endSheet(alert.window, returnCode: .cancel)
            reply("denied", nil)
        }
    }

    func revoke() {
        cancelPending()
        allowedOrigin = nil
    }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard let session, !session.isTornDown, message.webView === session.webView,
              message.frameInfo.isMainFrame,
              let pageURL = session.webView.url,
              let origin = NativeBrowserAuthority.origin(of: pageURL),
              message.frameInfo.request.url.flatMap(NativeBrowserAuthority.origin) == origin,
              session.browserAuthority.documentID != nil,
              let body = message.body as? [String: Any], let kind = body["kind"] as? String else {
            replyHandler("denied", nil); return
        }
        if kind == "permission" {
            guard pending.isEmpty, let window = session.webView.window,
                  session.browserAuthority.documentID != nil else {
                replyHandler("denied", nil); return
            }
            let needsHumanControl = session.browserAuthority.run != nil && !session.browserAuthority.isUserInControl
            if needsHumanControl { session.noteBrowserNeedsUser() }
            guard let documentID = session.browserAuthority.documentID else {
                replyHandler("denied", nil); return
            }
            let id = UUID(), epoch = session.browserTransferReviewEpoch
            let saved = session.sitePreferences.decision(for: origin, kind: .notifications, profileID: session.profileID)
            if saved == .deny { replyHandler("denied", nil); return }
            if saved == .allow && session.mayReuseSavedSiteAllow {
                authorizeSystemNotifications(session: session, origin: origin, pageURL: pageURL,
                                             documentID: documentID, epoch: epoch,
                                             remember: false, reply: replyHandler)
                return
            }
            let alert = NSAlert()
            alert.messageText = "Allow page notifications?"
            alert.informativeText = "\(origin) may show notifications. This choice is remembered for this site."
            BrowserDecisionAlert.configure(alert, allow: "Allow", deny: "Deny")
            pending[id] = (alert, replyHandler)
            BrowserDecisionAlert.beginSheet(alert, for: window) { [weak self] choice in
                guard let self, let (_, reply) = self.pending[id] else { return }
                self.pending.removeValue(forKey: id)
                guard !session.isTornDown, session.browserTransferReviewEpoch == epoch,
                      session.browserAuthority.documentID == documentID,
                      session.webView.url == pageURL else { reply("denied", nil); return }
                if session.browserAuthority.run != nil { session.takeOverBrowser() }
                guard choice == .alertFirstButtonReturn else {
                    session.sitePreferences.setDecision(.deny, for: origin, kind: .notifications,
                                                        profileID: session.profileID)
                    reply("denied", nil)
                    return
                }
                self.authorizeSystemNotifications(session: session, origin: origin, pageURL: pageURL,
                                                  documentID: documentID, epoch: epoch,
                                                  remember: true, reply: reply)
            }
            return
        }
        if kind == "show" && !session.canDeliverSiteNotification {
            session.noteBrowserNeedsUser()
            replyHandler("denied", nil)
            return
        }
        guard kind == "show", allowedOrigin == origin,
              session.sitePreferences.decision(for: origin, kind: .notifications,
                                               profileID: session.profileID) == .allow,
              let title = body["title"] as? String, let text = body["body"] as? String,
              title.utf8.count <= 512, text.utf8.count <= 2_048 else {
            replyHandler("denied", nil); return
        }
        recentDeliveries.removeAll { Date().timeIntervalSince($0) > 60 }
        guard recentDeliveries.count < 5 else { replyHandler("denied", nil); return }
        recentDeliveries.append(Date())
        let content = UNMutableNotificationContent()
        content.title = String(title.prefix(256))
        content.body = String(text.prefix(1_024))
        content.categoryIdentifier = NativeSystemNotificationDelegate.browserCategory
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            replyHandler(error == nil ? "submitted" : "denied", nil)
        }
    }

    private func authorizeSystemNotifications(session: LocalPreviewSession, origin: String, pageURL: URL,
                                              documentID: UUID, epoch: Int, remember: Bool,
                                              reply: @escaping (Any?, String?) -> Void) {
        Task { @MainActor [weak self] in
            let status = await session.notificationAuthorizationStatus()
            guard let self, !session.isTornDown,
                  session.browserTransferReviewEpoch == epoch,
                  session.browserAuthority.documentID == documentID,
                  session.webView.url == pageURL else { reply("denied", nil); return }
            // The user's Allow is kept even when macOS has not authorised Fusion yet.
            if remember {
                session.sitePreferences.setDecision(.allow, for: origin, kind: .notifications,
                                                    profileID: session.profileID)
            }
            guard status == .authorized || status == .provisional else {
                self.allowedOrigin = nil
                session.navigationIssue = "Fusion needs notification permission in System Settings → Notifications"
                reply("denied", nil)
                return
            }
            self.allowedOrigin = origin
            let center = UNUserNotificationCenter.current()
            NativeSystemNotificationDelegate.installIfNeeded(on: center)
            reply("granted", nil)
        }
    }

    private static let pageScript = #"""
    (() => {
      const bridge = window.webkit?.messageHandlers?.fusionNotification;
      if (!bridge) return;
      let permission = 'default';
      function FusionNotification(title, options) {
        if (!(this instanceof FusionNotification)) throw new TypeError('Use new Notification');
        if (permission !== 'granted') return;
        bridge.postMessage({kind: 'show', title: String(title).slice(0, 256),
          body: String(options?.body ?? '').slice(0, 1024)}).catch(() => {});
      }
      FusionNotification.prototype.close = function () {};
      FusionNotification.requestPermission = async function (callback) {
        try { permission = await bridge.postMessage({kind: 'permission'}) === 'granted' ? 'granted' : 'denied'; }
        catch { permission = 'denied'; }
        if (typeof callback === 'function') callback(permission);
        return permission;
      };
      Object.defineProperty(FusionNotification, 'permission', {get: () => permission});
      try { Object.defineProperty(window, 'Notification', {value: FusionNotification, configurable: true}); }
      catch { /* Browser denied replacement; the native bridge still denies direct unapproved posts. */ }
    })();
    """#
}

final class NativeSystemNotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NativeSystemNotificationDelegate()
    static let browserCategory = "fusion.browser"
    static let chatCategory = "fusion.chat"
    @MainActor private static var openChat: ((LocalProfileID, UUID) -> Void)?
    @MainActor private static var pendingChatTap: (LocalProfileID, UUID)?

    @MainActor static func setOpenChat(_ open: @escaping (LocalProfileID, UUID) -> Void) {
        openChat = open
        if let pendingChatTap {
            self.pendingChatTap = nil
            open(pendingChatTap.0, pendingChatTap.1)
        }
    }

    @MainActor static func installIfNeeded(on center: UNUserNotificationCenter = .current()) {
        if center.delegate == nil || center.delegate === shared { center.delegate = shared }
    }

    static func foregroundOptions(for category: String) -> UNNotificationPresentationOptions {
        category == chatCategory ? [] : [.banner, .list]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler(Self.foregroundOptions(for: notification.request.content.categoryIdentifier))
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        defer { completionHandler() }
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              response.notification.request.content.categoryIdentifier == Self.chatCategory,
              let ownerText = response.notification.request.content.userInfo["ownerID"] as? String,
              let threadText = response.notification.request.content.userInfo["threadID"] as? String,
              let ownerUUID = UUID(uuidString: ownerText), let threadID = UUID(uuidString: threadText),
              ownerUUID.uuidString.lowercased() == ownerText,
              threadID.uuidString.lowercased() == threadText else { return }
        Task { @MainActor in
            let destination = (LocalProfileID(ownerUUID), threadID)
            if let openChat = Self.openChat { openChat(destination.0, destination.1) }
            else { Self.pendingChatTap = destination }
        }
    }
}
