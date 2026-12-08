import Foundation
import WebKit

/// Resolve system denial before WebKit starts a location request or its timeout.
@MainActor
final class BrowserLocationBridge: NSObject, WKScriptMessageHandlerWithReply {
    private static let handlerName = "fusionLocation"
    private weak var session: LocalPreviewSession?

    init(session: LocalPreviewSession) { self.session = session }

    func install(on controller: WKUserContentController) {
        controller.addUserScript(WKUserScript(source: Self.pageScript, injectionTime: .atDocumentStart,
                                              forMainFrameOnly: false, in: .page))
        controller.addScriptMessageHandler(self, contentWorld: .page, name: Self.handlerName)
    }

    func remove(from controller: WKUserContentController) {
        controller.removeScriptMessageHandler(forName: Self.handlerName, contentWorld: .page)
    }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard let session, !session.isTornDown, message.webView === session.webView,
              let pageURL = session.webView.url,
              let origin = NativeBrowserAuthority.origin(of: pageURL),
              message.frameInfo.request.url.flatMap(NativeBrowserAuthority.origin) == origin,
              session.browserAuthority.documentID != nil,
              let body = message.body as? [String: Any], let kind = body["kind"] as? String else {
            replyHandler(1, nil); return
        }
        if kind == "error", let code = body["code"] as? Int, [1, 2].contains(code) {
            if session.mayReuseSavedSiteAllow,
               session.sitePreferences.decision(for: origin, kind: .location, profileID: session.profileID) == .allow {
                session.noteSystemLocationFailure(code)
            }
            replyHandler(1, nil)
            return
        }
        guard kind == "permission" else { replyHandler(1, nil); return }
        session.promptPagePermission([.location], origin: message.frameInfo.securityOrigin,
                                     frame: message.frameInfo) { [weak session] decision in
            guard let session, decision == .grant else { replyHandler(1, nil); return }
            replyHandler(session.systemLocationFailure() ?? 0, nil)
        }
    }

    private static let pageScript = #"""
    (() => {
      const bridge = window.webkit?.messageHandlers?.fusionLocation;
      const geo = navigator.geolocation;
      if (!bridge || !geo) return;
      const get = geo.getCurrentPosition.bind(geo);
      const watch = geo.watchPosition.bind(geo);
      const clear = geo.clearWatch.bind(geo);
      const watches = new Map();
      let nextWatch = 0;
      const failure = code => ({code, message: code === 2 ? 'Position unavailable' : 'Location permission denied',
        PERMISSION_DENIED: 1, POSITION_UNAVAILABLE: 2, TIMEOUT: 3});
      const report = callback => error => {
        if (error.code === 1 || error.code === 2)
          bridge.postMessage({kind: 'error', code: error.code}).catch(() => {});
        if (typeof callback === 'function') callback(error);
      };
      const permission = () => bridge.postMessage({kind: 'permission'}).catch(() => 1);
      Object.defineProperty(geo, 'getCurrentPosition', {configurable: true, value(success, error, options) {
        if (typeof success !== 'function') throw new TypeError('A success callback is required');
        permission().then(code => {
          if (code !== 0) { if (typeof error === 'function') error(failure(code)); return; }
          get(success, report(error), options);
        });
      }});
      Object.defineProperty(geo, 'watchPosition', {configurable: true, value(success, error, options) {
        if (typeof success !== 'function') throw new TypeError('A success callback is required');
        const id = ++nextWatch;
        watches.set(id, null);
        permission().then(code => {
          if (!watches.has(id)) return;
          if (code !== 0) {
            watches.delete(id);
            if (typeof error === 'function') error(failure(code));
            return;
          }
          watches.set(id, watch(success, report(error), options));
        });
        return id;
      }});
      Object.defineProperty(geo, 'clearWatch', {configurable: true, value(id) {
        const nativeID = watches.get(id);
        watches.delete(id);
        if (nativeID != null) clear(nativeID);
      }});
    })();
    """#
}
