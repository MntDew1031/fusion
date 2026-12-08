import AppKit
import WebKit

// Playwright's WebKit shell drops external URLs before its public request event.
// Intercept the real WebKit navigation decision without opening a native app.
final class ConsentProbe: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    var webView: WKWebView!
    var navigation: String?
    var violations: [[String: String]] = []
    var submitted = false
    var finished = false
    var buttonsDisabled = false
    var returning = false
    let input: [String: String]

    init(input: [String: String]) { self.input = input }

    func start() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(self, name: "violation")
        configuration.userContentController.addUserScript(WKUserScript(source: "document.addEventListener('securitypolicyviolation', e => window.webkit.messageHandlers.violation.postMessage({directive:e.effectiveDirective,blockedURI:e.blockedURI}));", injectionTime: .atDocumentStart, forMainFrameOnly: true))
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 900, height: 700), configuration: configuration)
        webView.navigationDelegate = self
        let cookie = HTTPCookie(properties: [.name: "wos-session", .value: input["cookie"]!, .domain: "127.0.0.1", .path: "/", .secure: "TRUE", HTTPCookiePropertyKey("HttpOnly"): "TRUE"])!
        configuration.websiteDataStore.httpCookieStore.setCookie(cookie) {
            self.webView.load(URLRequest(url: URL(string: self.input["url"]!)!))
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { self.finish() }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if let value = message.body as? [String: String] { violations.append(value) }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !submitted else { return }
        submitted = true
        let decision = input["decision"] == "deny" ? "deny" : "allow"
        webView.evaluateJavaScript("document.querySelector('button[value=\"\(decision)\"]').click(); JSON.stringify({disabled:[...document.querySelectorAll('button')].every(b=>b.disabled),returning:document.body.textContent.includes('Returning to Fusion…')})") { value, _ in
            if let json = value as? String, let data = json.data(using: .utf8), let result = try? JSONSerialization.jsonObject(with: data) as? [String: Bool] {
                self.buttonsDisabled = result["disabled"] == true
                self.returning = result["returning"] == true
            }
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if let url = navigationAction.request.url, url.scheme == "com.obsidian-raven.fusion.mac.dev" {
            navigation = url.absoluteString
            decisionHandler(.cancel)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self.finish() }
            return
        }
        decisionHandler(navigationAction.request.url?.host == "127.0.0.1" ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.host == "127.0.0.1", let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else { completionHandler(.cancelAuthenticationChallenge, nil) }
    }

    func finish() {
        guard !finished else { return }
        finished = true
        let result: [String: Any] = ["navigation": navigation as Any? ?? NSNull(), "violations": violations, "buttonsDisabled": buttonsDisabled, "returning": returning, "observer": "WKNavigationDelegate.decidePolicyFor"]
        let data = try! JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
        print(String(data: data, encoding: .utf8)!)
        NSApplication.shared.terminate(nil)
    }
}

let input = try JSONSerialization.jsonObject(with: FileHandle.standardInput.readDataToEndOfFile()) as! [String: String]
let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let probe = ConsentProbe(input: input)
probe.start()
app.run()
