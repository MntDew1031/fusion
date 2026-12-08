#if FUSION_QA_PROFILE && !FUSION_VISUAL_QA_PROFILE && !FUSION_CHATGPT_CATALOG_QA
import Darwin
import Foundation
import WebKit

/// Private QA evidence for the currently controlled browser tab. Production
/// builds contain no process-ID lookup or diagnostic writer.
@MainActor enum NativeBrowserRendererPIDDiagnostic {
    struct Record: Codable, Equatable {
        let appPID: pid_t
        let pid: pid_t
        let url: String
        let paneID: UUID
        let sessionID: UUID
        let runID: UUID
        let documentID: UUID
        let observedAt: Date
    }

    static func record(session: LocalPreviewSession) {
        let authority = session.browserAuthority
        guard !session.isTornDown, !authority.isUserInControl,
              let run = authority.run, let documentID = authority.documentID,
              let url = session.webView.url, url == authority.documentURL,
              !session.webView.isLoading,
              let pid = webContentPID(session.webView),
              let record = validatedRecord(pid: pid, url: url, paneID: session.paneID,
                                           sessionID: authority.sessionID, runID: run.id,
                                           documentID: documentID) else {
            clear(paneID: session.paneID)
            return
        }
        guard let destination = file(for: session.paneID),
              let data = try? JSONEncoder().encode(record) else { return }
        do {
            try data.write(to: destination, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        } catch {
            clear(paneID: session.paneID)
        }
    }

    static func clear(paneID: UUID) {
        guard let destination = file(for: paneID) else { return }
        try? FileManager.default.removeItem(at: destination)
    }

    static func validatedRecord(pid: pid_t, url: URL, paneID: UUID, sessionID: UUID,
                                runID: UUID, documentID: UUID, observedAt: Date = Date()) -> Record? {
        guard pid > 0, case .success = LocalPreviewURLPolicy.validate(url),
              let host = url.host?.lowercased(), LocalPreviewURLPolicy.allowedHosts.contains(host),
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else { return nil }
        return Record(appPID: getpid(), pid: pid, url: url.absoluteString, paneID: paneID,
                      sessionID: sessionID, runID: runID, documentID: documentID, observedAt: observedAt)
    }

    private static func file(for paneID: UUID) -> URL? {
        guard Bundle.main.bundleIdentifier?.hasPrefix("com.obsidian-raven.fusion.mac.qa.") == true else { return nil }
        return NativeQAProfile.configuration.root.appendingPathComponent(
            "browser-agent-webcontent-\(paneID.uuidString.lowercased()).json")
    }

    private static func webContentPID(_ webView: WKWebView) -> pid_t? {
        let selector = NSSelectorFromString("_webProcessIdentifier")
        guard webView.responds(to: selector) else { return nil }
        let method = unsafeBitCast(webView.method(for: selector),
                                   to: (@convention(c) (AnyObject, Selector) -> pid_t).self)
        let pid = method(webView, selector)
        return pid > 0 ? pid : nil
    }
}
#endif
