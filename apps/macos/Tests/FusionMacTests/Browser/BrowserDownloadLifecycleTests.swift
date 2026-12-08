import AppKit
import Foundation
import WebKit
import XCTest
@testable import FusionMac

@MainActor
final class BrowserDownloadLifecycleTests: XCTestCase {
    func testBrowser300AgentDownloadApprovalAfterNinetySecondsCompletes() async throws {
        let script = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/browser287/server.py")
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = [script.path, "--port", "0"]
        let output = Pipe()
        server.standardOutput = output
        server.standardError = FileHandle.nullDevice
        try server.run()
        defer { server.terminate(); server.waitUntilExit() }
        let page = try XCTUnwrap(URL(string: String(decoding: output.fileHandleForReading.availableData,
            as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
        let directory = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("fusion-delayed-review-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        session.browserDownloadDirectoryOverride = directory
        session.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        let started = Date()
        session.browserTransferNow = { started }
        var reviewed: BrowserTransferRequest?
        var releaseReview: CheckedContinuation<Bool, Never>?
        defer { releaseReview?.resume(returning: false) }
        var toolReturned = false
        session.onTransferReview = { request in
            reviewed = request
            session.browserTransferNow = { started.addingTimeInterval(90) }
            return await withCheckedContinuation { releaseReview = $0 }
        }
        session.navigate(to: page.absoluteString)
        try await until("initial page", session: session) { !session.webView.isLoading && session.browserAuthority.documentID != nil }
        try session.allowBrowserAgentOnCurrentSite()
        let binding = try NativeBrowserRunBinding(session: session)
        let result = try await binding.execute(.init(callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId, toolName: "browser_snapshot", arguments: .init()))
        let snapshot = try JSONDecoder().decode(NativeBrowserDOMSnapshot.self, from: Data(result.output.utf8))
        let link = try XCTUnwrap(snapshot.controls.first { $0.name == "Download" })
        let click = Task { @MainActor in
            let result = try await binding.execute(.init(callID: UUID().uuidString.lowercased(),
                grantID: binding.configuration.grantId, toolName: "browser_click",
                arguments: .init(documentId: snapshot.documentID, ref: link.ref)))
            toolReturned = true
            return result
        }
        try await until("pending review", session: session) { releaseReview != nil }
        guard let reviewDecision = releaseReview else {
            click.cancel()
            _ = await click.result
            return
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(toolReturned, "The tool must not let normal runtime completion revoke a pending review")
        reviewDecision.resume(returning: true)
        releaseReview = nil
        let clickResult = try await click.value
        XCTAssertTrue(clickResult.success)
        XCTAssertTrue(toolReturned)
        try await until("review and terminal transfer", session: session) {
            reviewed != nil && session.downloadRecords.contains { ["Needs Save", "Blocked", "Cancelled"].contains($0.status) }
        }
        XCTAssertEqual(reviewed?.runID, session.browserAuthority.run?.id)
        XCTAssertEqual(reviewed?.agentRequestID, session.agentTransferSource?.requestID)
        XCTAssertEqual(reviewed?.documentID.uuidString.lowercased(), snapshot.documentID)
        let approved = try XCTUnwrap(session.downloadRecords.first { $0.status == "Needs Save" },
                                     "The approved download must complete after 90 seconds")
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let bytes = try files.map { try Data(contentsOf: $0) }
        let expected = try Data(contentsOf: script.deletingLastPathComponent().appendingPathComponent("harmless.txt"))
        XCTAssertTrue(bytes.contains(expected), "The real WKDownload must finish writing the fixture bytes")
        reviewed = nil
        session.navigate(to: page.appendingPathComponent("download").absoluteString)
        try await until("separate human download", session: session) {
            session.downloadRecords.contains { $0.id != approved.id && $0.status == "Needs Save" }
        }
        XCTAssertNil(reviewed, "A native human navigation must not inherit the previous agent request")
        XCTAssertNil(session.browserAuthority.run)
    }

    func testBrowser300ToolWaitsForExactHeldDownloadConversion() async throws {
        let script = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/browser287/server.py")
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = [script.path, "--port", "0"]
        let output = Pipe()
        server.standardOutput = output
        server.standardError = FileHandle.nullDevice
        try server.run()
        defer { server.terminate(); server.waitUntilExit() }
        let page = try XCTUnwrap(URL(string: String(decoding: output.fileHandleForReading.availableData,
            as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
        let session = LocalPreviewSession(paneID: UUID())
        session.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        let delegate = DeferredDownloadConversionDelegate(session: session)
        session.webView.navigationDelegate = delegate
        defer { session.tearDown() }
        session.navigate(to: page.absoluteString)
        try await until("initial held-conversion page", session: session) {
            !session.webView.isLoading && session.browserAuthority.documentID != nil
        }
        try session.allowBrowserAgentOnCurrentSite()
        let binding = try NativeBrowserRunBinding(session: session)
        let result = try await binding.execute(.init(callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId, toolName: "browser_snapshot", arguments: .init()))
        let snapshot = try JSONDecoder().decode(NativeBrowserDOMSnapshot.self, from: Data(result.output.utf8))
        let link = try XCTUnwrap(snapshot.controls.first { $0.name == "Download" })
        var returned = false
        let click = Task { @MainActor in
            defer { returned = true }
            return try await binding.execute(.init(callID: UUID().uuidString.lowercased(),
                grantID: binding.configuration.grantId, toolName: "browser_click",
                arguments: .init(documentId: snapshot.documentID, ref: link.ref)))
        }
        try await until("exact held conversion", session: session) {
            delegate.heldConversion != nil && !session.webView.isLoading
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(returned, "The exact admitted conversion still owns this originating tool")
        binding.cancel()
        _ = await click.result
        delegate.deliverHeldConversion()
        XCTAssertTrue(session.downloadRecords.isEmpty, "The late cancelled source must not become a human download")
    }

    func testLateDownloadConversionCannotSettleNewerSameURLNavigation() async throws {
        let script = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/browser287/server.py")
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = [script.path, "--port", "0"]
        let output = Pipe()
        server.standardOutput = output
        server.standardError = FileHandle.nullDevice
        try server.run()
        defer { server.terminate(); server.waitUntilExit() }
        let address = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let page = try XCTUnwrap(URL(string: address))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("fusion-conversion-owner-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = LocalPreviewSession(paneID: UUID())
        session.browserDownloadDirectoryOverride = directory
        session.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        let delegate = DeferredDownloadConversionDelegate(session: session)
        session.webView.navigationDelegate = delegate
        defer { session.tearDown() }
        session.navigate(to: page.absoluteString)
        try await until("initial owned document", session: session) {
            !session.webView.isLoading && session.browserAuthority.documentID != nil
        }
        session.navigate(to: page.appendingPathComponent("download").absoluteString)
        try await until("held real conversion", session: session) {
            delegate.heldConversion != nil && !session.webView.isLoading && session.webView.url == page
        }
        var deliveredLateConversion = false
        delegate.beforeNextFinish = {
            deliveredLateConversion = true
            XCTAssertNil(session.browserAuthority.documentID)
            delegate.deliverHeldConversion()
            XCTAssertNil(session.browserAuthority.documentID,
                "An older conversion callback settled a newer navigation before its owned finish callback")
        }
        // Same URL is deliberate: URL/back-forward-item equality cannot identify
        // this new navigation. All callback objects come from actual WebKit.
        session.navigate(to: page.absoluteString)
        try await until("newer owned finish", session: session) {
            deliveredLateConversion && !session.webView.isLoading && session.browserAuthority.documentID != nil
        }
        XCTAssertTrue(deliveredLateConversion)
        XCTAssertEqual(session.browserAuthority.documentURL, page)
    }

    func testResponseDownloadRestoresPageAndStopCancelsAgentSave() async throws {
        let script = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/browser287/server.py")
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = [script.path, "--port", "0"]
        let output = Pipe()
        server.standardOutput = output
        server.standardError = Pipe()
        try server.run()
        defer { server.terminate(); server.waitUntilExit() }
        let address = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let page = try XCTUnwrap(URL(string: address))

        let directory = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("fusion-browser-download-lifecycle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        let session = LocalPreviewSession(paneID: UUID())
        session.browserDownloadDirectoryOverride = directory
        session.onTransferReview = { _ in true }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = session.webView
        defer { session.stopBrowserAgentAccess(); session.tearDown(); window.orderOut(nil) }
        session.navigate(to: page.absoluteString)
        try await until("initial page", session: session) { !session.webView.isLoading && session.webView.url == page &&
            session.browserAuthority.documentID != nil }
        try session.allowBrowserAgentOnCurrentSite()
        let binding = try NativeBrowserRunBinding(session: session)
        let snapshot = try await binding.execute(.init(callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId, toolName: "browser_snapshot", arguments: .init()))
        let initial = try JSONDecoder().decode(NativeBrowserDOMSnapshot.self, from: Data(snapshot.output.utf8))
        let link = try XCTUnwrap(initial.controls.first { $0.name == "Download" })
        let click = Task { @MainActor in
            try await binding.execute(.init(callID: UUID().uuidString.lowercased(),
                grantID: binding.configuration.grantId, toolName: "browser_click",
                arguments: .init(documentId: initial.documentID, ref: link.ref)))
        }
        try await until("saving sheet", session: session) { session.downloadRecords.contains { $0.status == "Saving" } }
        XCTAssertEqual(session.webView.url, page)
        XCTAssertNotNil(session.browserAuthority.documentID,
            "A response converted to a download must leave the rendered page usable; " +
            "webLoading=\(session.webView.isLoading), sessionLoading=\(session.isLoading), " +
            "currentURL=\(String(describing: session.currentURL)), " +
            "item=\(String(describing: session.webView.backForwardList.currentItem?.url)), " +
            "documentURL=\(String(describing: session.browserAuthority.documentURL))")
        binding.cancel()
        try await until("Stop cancels save", session: session) { session.browserAuthority.run == nil &&
            session.downloadRecords.contains { $0.status == "Cancelled" } }
        _ = await click.result
        try await until("Stop removes stage", session: session) {
            (try? FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty) == true
        }
    }

    private func until(_ stage: String, session: LocalPreviewSession, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition() {
            if ContinuousClock.now >= deadline {
                return XCTFail("Browser download fixture did not reach \(stage): " +
                    "records=\(session.downloadRecords.map { "\($0.filename):\($0.status)" }), " +
                    "run=\(session.browserAuthority.run != nil), issue=\(String(describing: session.navigationIssue)), " +
                    "needsUser=\(String(describing: session.browserNeedsUserNotice))")
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

@MainActor
private final class DeferredDownloadConversionDelegate: NSObject, WKNavigationDelegate {
    let session: LocalPreviewSession
    var heldConversion: (WKWebView, WKNavigationResponse, WKDownload)?
    var beforeNextFinish: (() -> Void)?
    init(session: LocalPreviewSession) { self.session = session }

    func deliverHeldConversion() {
        guard let (view, response, download) = heldConversion else { return }
        heldConversion = nil
        session.webView(view, navigationResponse: response, didBecome: download)
    }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        session.webView(webView, decidePolicyFor: action, decisionHandler: decisionHandler)
    }
    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        session.webView(webView, decidePolicyFor: response, decisionHandler: decisionHandler)
    }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        // Retain real identity without writing a file or showing a save panel.
        // The delayed owner callback must be stale regardless of download state.
        download.cancel(nil)
        heldConversion = (webView, navigationResponse, download)
    }
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        session.webView(webView, didStartProvisionalNavigation: navigation)
    }
    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        session.webView(webView, didReceiveServerRedirectForProvisionalNavigation: navigation)
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let before = beforeNextFinish
        beforeNextFinish = nil
        before?()
        session.webView(webView, didFinish: navigation)
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        session.webView(webView, didFail: navigation, withError: error)
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        session.webView(webView, didFailProvisionalNavigation: navigation, withError: error)
    }
}
