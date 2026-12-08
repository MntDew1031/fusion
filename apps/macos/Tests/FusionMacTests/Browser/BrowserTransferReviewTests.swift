import AppKit
import Foundation
import XCTest
@testable import FusionMac

@MainActor
final class BrowserTransferReviewTests: XCTestCase {
    func testBrowser300ReviewContextBelongsOnlyToExactRegisteredTransfer() async throws {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        let page = URL(string: "http://localhost/review-context")!
        session.webView.loadHTMLString("<html><body>Ready</body></html>", baseURL: page)
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while session.webView.isLoading || session.browserAuthority.documentID == nil {
            guard ContinuousClock.now < deadline else { return XCTFail("Browser fixture did not settle") }
            try await Task.sleep(for: .milliseconds(20))
        }
        try session.allowBrowserAgentOnCurrentSite()
        let run = try session.beginBrowserAgentRun()
        let snapshot = try await session.browserSnapshot(for: run)
        let probe = BrowserTransferContextProbe()
        let context = NativeBrowserTransferReviewContext(begin: { request, remaining in
            XCTAssertGreaterThan(remaining, .seconds(590))
            XCTAssertLessThanOrEqual(remaining, .seconds(600))
            probe.record("begin:" + request.id.uuidString)
        }, end: { probe.record("end:" + $0.id.uuidString) })
        let contextID = try session.installBrowserTransferReviewContext(context, for: run)
        let ticket = try session.browserAuthority.begin(.click, for: run, document: snapshot.documentID,
            actualURL: session.webView.url, isLoading: false)
        try session.beginBrowserAgentTransferSource(for: ticket)
        let source = try XCTUnwrap(session.agentTransferSource)
        session.browserAuthority.finish(ticket)
        session.removeBrowserTransferReviewContext(contextID)
        XCTAssertTrue(probe.values.isEmpty, "Starting an operation or navigation must not pause generation")
        let request = BrowserTransferRequest(kind: .download, sourceURL: page, suggestedFilename: "fixture.txt",
            sessionID: session.browserAuthority.sessionID, documentID: source.documentID,
            runID: run.id, agentRequestID: source.requestID, expiresAt: source.expiresAt)
        session.onTransferReview = { request in probe.record("sheet:" + request.id.uuidString); return true }
        let unregistered = await session.requestBrowserTransferReview(request)
        XCTAssertFalse(unregistered)
        XCTAssertTrue(probe.values.isEmpty)
        session.registerBrowserTransfer(request, source: source)
        let approved = await session.requestBrowserTransferReview(request)
        XCTAssertTrue(approved)
        XCTAssertEqual(probe.values, ["begin:", "sheet:", "end:"].map { $0 + request.id.uuidString })
        session.finishBrowserTransfer(request)
        let finished = await session.requestBrowserTransferReview(request)
        XCTAssertFalse(finished)
        XCTAssertEqual(probe.values.count, 3)
    }

    func testBrowser300CapturedAgentRequestSurvivesNinetySecondApproval() async throws {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        let page = URL(string: "https://example.com/form")!
        session.webView.loadHTMLString("<html><body>Ready</body></html>", baseURL: page)
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while session.webView.isLoading || session.browserAuthority.documentID == nil {
            if ContinuousClock.now >= deadline { return XCTFail("Browser fixture did not settle") }
            try await Task.sleep(for: .milliseconds(20))
        }
        let started = Date()
        session.browserTransferNow = { started }
        try session.allowBrowserAgentOnCurrentSite()
        let run = try session.beginBrowserAgentRun()
        let snapshot = try await session.browserSnapshot(for: run)
        let ticket = try session.browserAuthority.begin(.click, for: run, document: snapshot.documentID,
            actualURL: session.webView.url, isLoading: false)
        try session.beginBrowserAgentTransferSource(for: ticket)
        let source = try XCTUnwrap(session.agentTransferSource)
        session.browserAuthority.finish(ticket)
        let request = BrowserTransferRequest(kind: .download, sourceURL: page.appendingPathComponent("download"),
            suggestedFilename: "fixture.txt", sessionID: session.browserAuthority.sessionID,
            documentID: snapshot.documentID, runID: run.id, agentRequestID: source.requestID, expiresAt: source.expiresAt)
        session.registerBrowserTransfer(request, source: source)
        XCTAssertTrue(session.canApproveBrowserTransfer(request))
        session.browserTransferNow = { started.addingTimeInterval(90) }
        XCTAssertTrue(session.canApproveBrowserTransfer(request), "A pending exact request must remain approvable after 90 seconds")
        let next = try session.browserAuthority.begin(.click, for: run, document: snapshot.documentID,
            actualURL: session.webView.url, isLoading: false)
        try session.beginBrowserAgentTransferSource(for: next)
        session.browserAuthority.finish(next)
        XCTAssertNotEqual(session.agentTransferSource?.requestID, source.requestID)
        XCTAssertTrue(session.canApproveBrowserTransfer(request), "A later operation cannot relabel the captured transfer")
        let forged = BrowserTransferRequest(kind: .download, sourceURL: request.sourceURL,
            suggestedFilename: request.suggestedFilename, sessionID: request.sessionID,
            documentID: request.documentID, runID: request.runID, agentRequestID: UUID(), expiresAt: source.expiresAt)
        session.registerBrowserTransfer(forged, source: source)
        XCTAssertFalse(session.canApproveBrowserTransfer(forged), "Run and document alone cannot bind a different operation")
        session.browserTransferNow = { started.addingTimeInterval(600) }
        XCTAssertFalse(session.canApproveBrowserTransfer(request))
        XCTAssertTrue(session.downloadNotice?.contains("expired") == true)
    }

    func testBrowser300HumanTransferInputCannotClaimUndrainedAgentRequest() async throws {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        let page = URL(string: "https://example.com/form")!
        session.webView.loadHTMLString("<html><body>Ready</body></html>", baseURL: page)
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while session.webView.isLoading || session.browserAuthority.documentID == nil {
            if ContinuousClock.now >= deadline { return XCTFail("Browser fixture did not settle") }
            try await Task.sleep(for: .milliseconds(20))
        }
        try session.allowBrowserAgentOnCurrentSite()
        let run = try session.beginBrowserAgentRun()
        let snapshot = try await session.browserSnapshot(for: run)
        let ticket = try session.browserAuthority.begin(.click, for: run, document: snapshot.documentID,
            actualURL: session.webView.url, isLoading: false)
        try session.beginBrowserAgentTransferSource(for: ticket)
        let source = try XCTUnwrap(session.agentTransferSource)
        session.recordBrowserHumanInput()
        XCTAssertTrue(session.hasExplicitBrowserControl)
        XCTAssertNil(session.browserHumanInputID, "A late callback remains ambiguous while the old action owns admission")
        XCTAssertFalse(session.canContinueBrowserAgentTransfer(source))
        session.browserAuthority.finish(ticket)
        session.recordBrowserHumanInput()
        XCTAssertNotNil(session.browserHumanInputID)
        XCTAssertFalse(session.canContinueBrowserAgentTransfer(source), "A new human input never revives a captured agent source")
        session.handBackBrowser()
        XCTAssertNil(session.browserHumanInputID)
        XCTAssertFalse(session.canContinueBrowserAgentTransfer(source), "Handback cannot restore pre-takeover transfer permits")
    }

    func testReviewBindsCapturedRunAndRejectsNavigationOrStop() async throws {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        let page = URL(string: "https://example.com/form")!
        session.webView.loadHTMLString("<html><body>Ready</body></html>", baseURL: page)
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while session.webView.isLoading || session.browserAuthority.documentID == nil {
            if ContinuousClock.now >= deadline { return XCTFail("Browser fixture did not settle") }
            try await Task.sleep(for: .milliseconds(20))
        }
        try session.allowBrowserAgentOnCurrentSite()
        let run = try session.beginBrowserAgentRun()
        let snapshot = try await session.browserSnapshot(for: run)
        let ticket = try session.browserAuthority.begin(.navigate, for: run, document: snapshot.documentID,
            actualURL: session.webView.url, isLoading: session.webView.isLoading)
        try session.beginBrowserAgentTransferSource(for: ticket)
        session.browserAuthority.finish(ticket)
        let source = try XCTUnwrap(session.agentTransferSource)
        let request = BrowserTransferRequest(kind: .upload, sourceURL: page, suggestedFilename: "chosen.txt",
            sessionID: session.browserAuthority.sessionID, documentID: snapshot.documentID, runID: run.id, agentRequestID: source.requestID, expiresAt: source.expiresAt)
        session.registerBrowserTransfer(request, source: try XCTUnwrap(session.agentTransferSource))
        XCTAssertTrue(session.canApproveBrowserTransfer(request))
        session.invalidateBrowserDocument(to: page)
        XCTAssertFalse(session.canApproveBrowserTransfer(request))
        session.stopBrowserAgentAccess()
        XCTAssertFalse(session.canApproveBrowserTransfer(request))
    }
}

private final class BrowserTransferContextProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    var values: [String] { lock.withLock { entries } }
    func record(_ value: String) { lock.withLock { entries.append(value) } }
}
