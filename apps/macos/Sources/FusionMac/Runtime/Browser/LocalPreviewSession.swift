import AppKit
import CoreLocation
import Darwin
import Foundation
import Observation
import UserNotifications
import WebKit

struct BrowserDownloadRecord: Identifiable {
    let id: UUID
    var filename: String
    var status: String
    var canCancel: Bool { ["Starting", "Waiting for Downloads access", "Downloading", "Saving", "Needs Save"].contains(status) }
}

/// A retained browser session managing one WKWebView for a specific pane.
/// Holds state for address input, history navigation, loading/error status,
/// and security policy enforcement.
@MainActor @Observable
final class LocalPreviewSession: NSObject, WKNavigationDelegate, WKUIDelegate {
    typealias PageFindCompletion = @MainActor @Sendable (Bool) -> Void

    let paneID: UUID
    let profileID: String
    let isAgentOwned: Bool
    @ObservationIgnored private var privateDecisions: [String: [BrowserPermissionKind: BrowserSiteDecision]] = [:]
    let dataMode: BrowserDataMode
    let webView: WKWebView
    @ObservationIgnored let sitePreferences: BrowserSitePreferences

    var addressInput: String = ""
    var currentURL: URL? = nil
    var title: String? = nil
    var isLoading: Bool = false
    var estimatedProgress: Double = 0.0
    var canGoBack: Bool = false
    var canGoForward: Bool = false
    var navigationIssue: String? = nil
    var isFindPresented: Bool = false
    var findQuery: String = ""
    var findMatchFound: Bool? = nil
    var browserNeedsUserNotice: String? = nil
    private(set) var hasExplicitBrowserControl = false
    var downloadNotice: String? = nil
    private(set) var downloadRecords: [BrowserDownloadRecord] = []
    private(set) var browserTransferReviewEpoch = 0

    func cancelBrowserDownload(_ id: UUID) { browserDownloads?.cancelDownload(id) }

    func recordDownload(_ id: UUID, filename: String, status: String) {
        if let index = downloadRecords.firstIndex(where: { $0.id == id }) {
            downloadRecords[index].filename = filename
            downloadRecords[index].status = status
        } else {
            downloadRecords.insert(BrowserDownloadRecord(id: id, filename: filename, status: status), at: 0)
            while downloadRecords.count > 20,
                  let oldest = downloadRecords.lastIndex(where: { !$0.canCancel && $0.status != "Waiting for approval" && $0.status != "Finalizing" }) {
                downloadRecords.remove(at: oldest)
            }
        }
    }

    @ObservationIgnored var onOpenNewTab: ((URL) -> Void)?
    @ObservationIgnored var performBrowserTabAction: ((String, UUID?, URL?) throws -> NativeBrowserTabAction)?
    @ObservationIgnored var performBrowserResize: ((Int, Int) throws -> Void)?
    @ObservationIgnored var onTransferReview: ((BrowserTransferRequest) async -> Bool)?
    @ObservationIgnored var isBrowserAgentVisible: () -> Bool = { true }
    @ObservationIgnored var onUserNavigation: (() -> Void)?
    @ObservationIgnored var agentNavigationConsent: NativeBrowserNavigationConsent?
    @ObservationIgnored private var userNavigatedAddress: URL?
    @ObservationIgnored private var personUsedBrowserControls = false
    @ObservationIgnored private var humanNavigationDeadline: ContinuousClock.Instant?

    func noteBrowserNeedsUser() {
        enterBrowserUserControl()
        browserNeedsUserNotice = "This page action needs you to use the visible browser. Agent access stays paused for this action."
    }

    var canAcceptFirstAgentPage: Bool {
        !isTornDown && !isLoading && !webView.isLoading && !awaitingNavigationStart &&
            issuedNavigation == nil && currentNavigation == nil && addressInput.isEmpty &&
            !webView.canGoBack && !webView.canGoForward &&
            [currentURL, webView.url].allSatisfy { $0 == nil || $0?.absoluteString == "about:blank" }
    }

    var canReuseBorrowedAgentPage: Bool {
        !isTornDown && !personUsedBrowserControls && userNavigatedAddress == nil &&
            addressInput == currentURL?.absoluteString
    }

    func takeOverBrowser() {
        guard !isTornDown, browserAuthority.grant != nil else { return }
        personUsedBrowserControls = true
        hasExplicitBrowserControl = true
        enterBrowserUserControl()
        browserNeedsUserNotice = "You have control of this browser tab. Hand back to let the agent continue."
    }

    private func enterBrowserUserControl() {
        guard !isTornDown, browserAuthority.grant != nil,
              !browserAuthority.isUserInControl else { return }
        #if FUSION_QA_PROFILE && !FUSION_VISUAL_QA_PROFILE && !FUSION_CHATGPT_CATALOG_QA
        NativeBrowserRendererPIDDiagnostic.clear(paneID: paneID)
        #endif
        browserAuthority.takeOver()
        browserTransferReviewEpoch += 1
        revokeAgentTransferSource()
        browserDownloads?.cancelAgentTransfers()
        dismissPendingUploadPanels()
        dismissPendingPermissionPrompts()
        browserNotifications?.cancelPending()
        browserSnapshotOwner = nil
        browserDOM.invalidate()
    }

    func handBackBrowser() {
        guard !isTornDown, browserAuthority.isUserInControl else { return }
        browserAuthority.handBack()
        browserHumanInputID = nil
        hasExplicitBrowserControl = false
        browserSnapshotOwner = nil
        browserDOM.invalidate()
        browserNeedsUserNotice = nil
    }

    var canShowFind: Bool {
        !isTornDown && (currentURL != nil || webView.url != nil)
    }

    var canFindNextOrPrevious: Bool {
        !isTornDown && isFindPresented && canShowFind &&
        !findQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && findMatchFound != false
    }

    var isAgentControlConnected: Bool { browserAuthority.grant != nil }
    var canDeliverSiteNotification: Bool {
        browserAuthority.run == nil ||
            (browserAuthority.isUserInControl && hasExplicitBrowserControl)
    }

    var mayReuseSavedSiteAllow: Bool { canDeliverSiteNotification }

    var canImportPageSnapshot: Bool {
        browserAuthority.grant == nil && canAllowBrowserAgent && pendingBrowserDialog == nil
    }

    func pageSnapshotText() async throws -> String {
        guard canImportPageSnapshot, let url = webView.url else { throw NativeBrowserDOMEngineError.staleDocument }
        let document = findDocumentID
        let snapshot = try await browserDOM.snapshot(expectedURL: url)
        try Task.checkCancellation()
        guard canImportPageSnapshot, findDocumentID == document, webView.url == url else {
            throw NativeBrowserDOMEngineError.staleDocument
        }
        guard !snapshot.text.isEmpty else { throw NativeBrowserDOMEngineError.invalidText }
        return snapshot.text
    }

    var canAllowBrowserAgent: Bool {
        // SPA URL changes may have no didFinish callback. Eligibility uses live
        // readiness; Allow refreshes native document identity before granting.
        !isTornDown && isBrowserDocumentAvailable && !awaitingNavigationStart &&
        issuedNavigation == nil && !webView.isLoading && browserAuthority.pending == nil &&
        webView.url.flatMap(NativeBrowserAuthority.origin) != nil
    }

    /// Prepared native host; the local-runtime bridge must explicitly opt in.
    /// Merely opening a project never grants browser access.
    let browserAuthority = NativeBrowserAuthority()
    @ObservationIgnored lazy var browserDOM: NativeBrowserDOMEngine = {
        let engine = NativeBrowserDOMEngine(webView: webView)
        engine.authorizeAction = { [weak self] in
            guard let self, !self.isTornDown, self.isBrowserAgentVisible(),
                  let ticket = self.browserAuthority.pending,
                  self.browserAuthority.run == ticket.run,
                  self.browserAuthority.grant == ticket.run.grant,
                  self.browserAuthority.documentID == ticket.documentID,
                  self.browserAuthority.documentURL == ticket.url,
                  self.webView.url == ticket.url, !self.webView.isLoading,
                  let permit = try? self.browserAuthority.runPublicationPermit(for: ticket.run) else {
                return false
            }
            return permit.authorize()
        }
        return engine
    }()
    /// The renderer's opaque refs belong to the exact model run that produced
    /// them. A later run may target the same unchanged document, but it must
    /// inspect again before using any retained control reference.
    @ObservationIgnored private var browserSnapshotOwner: (runID: UUID, documentID: UUID)?
    @ObservationIgnored private var currentNavigation: WKNavigation?
    @ObservationIgnored private var issuedNavigation: WKNavigation?
    @ObservationIgnored private var awaitingNavigationStart = false
    @ObservationIgnored private var pendingHistoryTraversal: (token: String, target: URL)?
    @ObservationIgnored private var pendingRedirectURL: URL?
    private struct DownloadConversionAdmission {
        let source: AnyObject
        let agent: BrowserAgentTransferSource?
        let humanInputID: UUID?
        let navigationEpoch: UUID
        let renderedURL: URL?
        let isMainFrame: Bool
        var converted = false
        var settled = false
    }
    @ObservationIgnored private var navigationEpoch = UUID()
    @ObservationIgnored private var downloadConversion: DownloadConversionAdmission?
    @ObservationIgnored private var agentNavigationSource: BrowserAgentTransferSource?
    @ObservationIgnored private var browserInputMonitor: Any?
    @ObservationIgnored private(set) var browserHumanInputID: UUID?
    @ObservationIgnored private var lastCommittedPageURL: URL?
    @ObservationIgnored private var crashRecoveryAttempts: Set<URL> = []
    @ObservationIgnored private var recoveringPageURL: URL?
    @ObservationIgnored private var rendererRecoveryReport: (NativeBrowserAuthority.Run, RendererRecovery)?
    @ObservationIgnored private var rendererTerminationObserver: (NativeBrowserAuthority.Run, @MainActor (UUID, Bool) -> Void)?

    enum RendererRecovery: String {
        case rendererReloading, rendererReloaded, rendererRecoveryStopped

        var message: String {
            switch self {
            case .rendererReloading:
                return "The page crashed and is still reloading; earlier element references are stale. Wait for it to settle, then take a fresh snapshot."
            case .rendererReloaded:
                return "The page crashed and was reloaded; earlier element references are stale. Take a fresh browser_snapshot before acting. Do not replay the interrupted action."
            case .rendererRecoveryStopped:
                return "The page crashed and automatic reload stopped; earlier element references are stale. Stop browser actions and ask the user to reload manually."
            }
        }
    }

    func observeRendererTermination(for run: NativeBrowserAuthority.Run, _ observer: @escaping @MainActor (UUID, Bool) -> Void) {
        guard browserAuthority.run == run else { return }
        rendererTerminationObserver = (run, observer)
    }

    func nextRendererRecoveryReport(for run: NativeBrowserAuthority.Run) async throws -> RendererRecovery? {
        guard rendererRecoveryReport?.0 == run else { return nil }
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while rendererRecoveryReport?.0 == run, rendererRecoveryReport?.1 == .rendererReloading,
              browserAuthority.run == run, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        try Task.checkCancellation()
        guard browserAuthority.run == run, let report = rendererRecoveryReport, report.0 == run else { return nil }
        if report.1 != .rendererReloading { rendererRecoveryReport = nil }
        return report.1
    }

    private func settleRendererRecovery(_ report: RendererRecovery) {
        recoveringPageURL = nil
        if let pending = rendererRecoveryReport, pending.1 == .rendererReloading {
            rendererRecoveryReport = (pending.0, report)
        }
    }
    @ObservationIgnored private var wakeObserver: NSObjectProtocol?
    @ObservationIgnored private var wakeEpoch = UUID()
    @ObservationIgnored private var wakeCheckURL: URL?
    @ObservationIgnored private var isBrowserDocumentAvailable = false
    @ObservationIgnored private var findDocumentID = UUID()
    @ObservationIgnored private var currentFindRequestID: UUID?
    @ObservationIgnored var performPageFind: @MainActor (
        String, WKFindConfiguration, @escaping PageFindCompletion
    ) -> Void
    @ObservationIgnored var performHistoryNavigation: @MainActor (WKBackForwardListItem) -> WKNavigation?
    @ObservationIgnored var performAgentReload: @MainActor (URL) -> WKNavigation?
    @ObservationIgnored var performWakeReadyCheck: @MainActor (@escaping (Bool) -> Void) -> Void
    @ObservationIgnored var wakeReadyTimeout: Duration = .seconds(3)

    @ObservationIgnored private var kvoObservations: [NSKeyValueObservation] = []
    @ObservationIgnored private(set) var isTornDown: Bool = false
    @ObservationIgnored private var hasPendingPolicyCancellation = false
    @ObservationIgnored private var browserDownloads: BrowserDownloadCoordinator?
    @ObservationIgnored var browserDownloadDirectoryOverride: URL?
    @ObservationIgnored var browserDownloadPrepareStage: @Sendable (URL?) throws -> URL = {
        try BrowserDownloadFinalizer.prepareStage(in: $0)
    }
    @ObservationIgnored private var browserNotifications: BrowserNotificationBridge?
    @ObservationIgnored private var browserLocation: BrowserLocationBridge?
    @ObservationIgnored var notificationAuthorizationStatus: @MainActor () async -> UNAuthorizationStatus = {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }
    @ObservationIgnored var locationAuthorizationStatus: @MainActor () -> CLAuthorizationStatus = {
        CLLocationManager().authorizationStatus
    }
    @ObservationIgnored var locationServicesEnabled: @MainActor () -> Bool = {
        CLLocationManager.locationServicesEnabled()
    }
    @ObservationIgnored private var pendingBrowserDialog: PendingBrowserDialog?
    @ObservationIgnored private var pendingUploadPanels: [UUID: (NSOpenPanel, ([URL]?) -> Void)] = [:]
    private struct AgentUpload {
        let requestID: UUID
        var opened = false
        var approved: Bool?
    }

    enum BrowserUploadFailure: Error {
        case notApproved, chooserUnavailable
    }

    @ObservationIgnored private var agentUpload: AgentUpload?
    @ObservationIgnored var presentUploadPicker: (NSOpenPanel, NSWindow, @escaping (NSApplication.ModalResponse) -> Void) -> Void = {
        $0.beginSheetModal(for: $1, completionHandler: $2)
    }
    @ObservationIgnored var chosenUploadURLs: (NSOpenPanel) -> [URL] = { $0.urls }
    @ObservationIgnored private var pendingAgentUploads: [UUID: UUID] = [:]
    @ObservationIgnored private var pendingPermissionPrompts: [UUID: (NSAlert, (WKPermissionDecision) -> Void)] = [:]
    @ObservationIgnored var browserTransferNow: @Sendable () -> Date = { Date() }
    @ObservationIgnored private(set) var agentTransferSource: BrowserAgentTransferSource?
    @ObservationIgnored private var revokedAgentTransferUntil: Date?
    @ObservationIgnored private var agentTransferReviews: [UUID: (BrowserTransferRequest, BrowserAgentTransferSource, Int)] = [:]

    @ObservationIgnored private var activeTransferReviewContext: (id: UUID, run: NativeBrowserAuthority.Run, context: NativeBrowserTransferReviewContext)?

    func installBrowserTransferReviewContext(_ context: NativeBrowserTransferReviewContext?, for run: NativeBrowserAuthority.Run) throws -> UUID? {
        guard let context else { return nil }
        guard browserAuthority.run == run, activeTransferReviewContext == nil else { throw NativeBrowserAuthority.Failure.busy }
        let id = UUID()
        activeTransferReviewContext = (id, run, context)
        return id
    }

    func removeBrowserTransferReviewContext(_ id: UUID?) {
        if let id, activeTransferReviewContext?.id == id { activeTransferReviewContext = nil }
    }

    struct BrowserAgentTransferSource {
        let requestID: UUID
        let run: NativeBrowserAuthority.Run
        let documentID: UUID
        let pageURL: URL
        let requestedURL: URL?
        let permit: NativeBrowserPublicationPermit
        let startedAt: Date
        let reviewContext: NativeBrowserTransferReviewContext?
        var expiresAt: Date { startedAt.addingTimeInterval(600) }
    }

    func beginBrowserAgentTransferSource(for ticket: NativeBrowserAuthority.Operation,
                                         requestedURL: URL? = nil) throws {
        guard browserAuthority.pending == ticket, browserAuthority.run == ticket.run,
              browserAuthority.documentID == ticket.documentID,
              browserAuthority.mayPublish(ticket, actualURL: webView.url, isLoading: webView.isLoading) else {
            throw NativeBrowserAuthority.Failure.staleDocument
        }
        browserHumanInputID = nil
        agentTransferSource = BrowserAgentTransferSource(requestID: ticket.id, run: ticket.run, documentID: ticket.documentID,
            pageURL: ticket.url, requestedURL: requestedURL,
            permit: try browserAuthority.runPublicationPermit(for: ticket.run), startedAt: browserTransferNow(),
            reviewContext: activeTransferReviewContext.flatMap { $0.run == ticket.run ? $0.context : nil })
    }

    func registerBrowserTransfer(_ request: BrowserTransferRequest, source: BrowserAgentTransferSource) {
        agentTransferReviews[request.id] = (request, source, browserTransferReviewEpoch)
    }

    func finishBrowserTransfer(_ request: BrowserTransferRequest) {
        agentTransferReviews.removeValue(forKey: request.id)
    }

    func requestBrowserTransferReview(_ request: BrowserTransferRequest) async -> Bool {
        guard let (stored, source, _) = agentTransferReviews[request.id], stored == request,
              canApproveBrowserTransfer(request),
              let onTransferReview, !Task.isCancelled else { return false }
        if let context = source.reviewContext {
            do {
                try await context.begin(request, .seconds(request.expiresAt.timeIntervalSince(browserTransferNow())))
            } catch { return false }
            guard canApproveBrowserTransfer(request), !Task.isCancelled else {
                try? await context.end(request)
                return false
            }
            let approved = await onTransferReview(request)
            do { try await context.end(request) }
            catch { return false }
            return approved && canApproveBrowserTransfer(request) && !Task.isCancelled
        }
        let approved = await onTransferReview(request)
        return approved && canApproveBrowserTransfer(request) && !Task.isCancelled
    }

    func canApproveBrowserTransfer(_ request: BrowserTransferRequest) -> Bool {
        guard let (stored, source, epoch) = agentTransferReviews[request.id], stored == request,
              !isTornDown, browserTransferReviewEpoch == epoch,
              request.sessionID == browserAuthority.sessionID,
              request.documentID == source.documentID, request.runID == source.run.id,
              request.agentRequestID == source.requestID, request.expiresAt == source.expiresAt,
              canContinueBrowserAgentTransfer(source) else { return false }
        return true
    }

    func canContinueBrowserAgentTransfer(_ source: BrowserAgentTransferSource) -> Bool {
        guard browserTransferNow() < source.expiresAt else {
            downloadNotice = "The agent transfer expired. Ask again to start a new request."
            return false
        }
        return !isTornDown && browserAuthority.run == source.run &&
            browserAuthority.grant == source.run.grant && source.permit.authorize()
    }

    private func agentSourceForNavigation(to url: URL?) -> BrowserAgentTransferSource? {
        guard let source = agentTransferSource,
              canContinueBrowserAgentTransfer(source),
              source.requestedURL == nil || source.requestedURL == url,
              browserAuthority.pending?.id == source.requestID ||
                (issuedNavigation != nil && source.requestedURL == url) else { return nil }
        return source
    }

    func recordBrowserHumanInput() {
        personUsedBrowserControls = true
        // An undrained agent callback cannot borrow a later physical input's ownership.
        let unambiguous = browserAuthority.pending == nil && !browserDOM.hasPendingAction &&
            agentNavigationSource == nil && issuedNavigation == nil
        browserHumanInputID = unambiguous ? UUID() : nil
        humanNavigationDeadline = unambiguous ? ContinuousClock.now + .seconds(2) : nil
        if browserAuthority.run != nil { takeOverBrowser() }
    }

    func recordHumanNavigation(to url: URL, navigationType: WKNavigationType, isMainFrame: Bool) {
        guard isMainFrame, let deadline = humanNavigationDeadline, ContinuousClock.now < deadline,
              browserAuthority.run == nil || browserAuthority.isUserInControl,
              [.linkActivated, .formSubmitted].contains(navigationType),
              case .success = LocalPreviewURLPolicy.validate(url) else { return }
        humanNavigationDeadline = nil
        userNavigatedAddress = url
    }

    func waitForBrowserAgentTransfer(_ source: BrowserAgentTransferSource) async throws {
        while true {
            try Task.checkCancellation()
            try browserAuthority.requireAgentControl()
            guard canContinueBrowserAgentTransfer(source) else { throw NativeRuntimeError.cancelled }
            let navigating = (agentNavigationSource?.requestID == source.requestID ||
                (agentTransferSource?.requestID == source.requestID && issuedNavigation != nil)) &&
                (webView.isLoading || awaitingNavigationStart || issuedNavigation != nil || currentNavigation != nil)
            let transferring = browserDownloads?.hasTransfer(for: source.requestID) == true ||
                pendingAgentUploads.values.contains(source.requestID) ||
                agentTransferReviews.values.contains { $0.1.requestID == source.requestID }
            let converting = downloadConversion.map {
                $0.agent?.requestID == source.requestID && !$0.converted && $0.navigationEpoch == navigationEpoch
            } ?? false
            guard navigating || converting || transferring else { return }
            // A single bounded native join keeps the originating tool alive through review and save.
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    var hasUnattributedRecentAgentTransfer: Bool {
        revokedAgentTransferUntil.map { browserTransferNow() < $0 } ?? false
    }

    private func revokeAgentTransferSource() {
        if let source = agentTransferSource { revokedAgentTransferUntil = source.expiresAt }
        agentTransferSource = nil
        agentTransferReviews.removeAll()
    }

    private struct PendingBrowserDialog {
        let id: UUID
        let kind: String
        let message: String
        let requiresUser: Bool
        let documentID: UUID
        let runID: UUID?
        let ownerRunID: UUID?
        let alert: NSAlert
        let resolve: (Bool, String?) -> Void
    }

    private static func boundedPageText(_ value: String, bytes: Int) -> String {
        var data = Data(value.utf8.prefix(bytes))
        while !data.isEmpty {
            if let text = String(data: data, encoding: .utf8) { return text }
            data.removeLast()
        }
        return ""
    }

    var hasPendingBrowserDialog: Bool { pendingBrowserDialog != nil }

    var browserDialogSnapshot: NativeBrowserDOMDialog? {
        guard let pendingBrowserDialog, pendingBrowserDialog.runID != nil else { return nil }
        return NativeBrowserDOMDialog(id: pendingBrowserDialog.id.uuidString.lowercased(),
            kind: pendingBrowserDialog.kind,
            untrustedPageMessage: pendingBrowserDialog.requiresUser ? nil : pendingBrowserDialog.message)
    }

    func handleBrowserAgentDialog(dialogID: UUID, accept: Bool, text: String?,
                                  documentID: UUID, run: NativeBrowserAuthority.Run) async throws {
        if pendingBrowserDialog?.runID == nil, pendingBrowserDialog != nil {
            noteBrowserNeedsUser()
            throw NativeBrowserDOMEngineError.needsUser
        }
        guard let dialog = pendingBrowserDialog, dialog.id == dialogID,
              dialog.documentID == documentID, dialog.runID == run.id,
              browserAuthority.run == run, browserAuthority.documentID == documentID,
              webView.url == browserAuthority.documentURL,
              let permit = try? browserAuthority.runPublicationPermit(for: run),
              permit.authorize(), isBrowserAgentVisible() else {
            throw NativeBrowserAuthority.Failure.staleDocument
        }
        guard !dialog.requiresUser,
              (dialog.kind == "alert" && accept && text == nil) ||
              (dialog.kind == "confirm" && text == nil) ||
              (dialog.kind == "prompt" && (!accept || (text != nil && text!.utf8.count <= 8_192))) else {
            noteBrowserNeedsUser()
            throw NativeBrowserDOMEngineError.needsUser
        }
        pendingBrowserDialog = nil
        dialog.alert.window.sheetParent?.endSheet(dialog.alert.window,
            returnCode: accept ? .alertFirstButtonReturn : .alertSecondButtonReturn)
        dialog.resolve(accept, accept ? text : nil)
    }

    private func dismissPendingBrowserDialog() {
        guard let dialog = pendingBrowserDialog else { return }
        pendingBrowserDialog = nil
        dialog.alert.window.sheetParent?.endSheet(dialog.alert.window, returnCode: .cancel)
        dialog.resolve(false, nil)
    }

    private func dismissPendingUploadPanels() {
        let pending = pendingUploadPanels
        pendingUploadPanels.removeAll()
        pendingAgentUploads.removeAll()
        for (_, (panel, complete)) in pending {
            panel.cancel(nil)
            complete(nil)
        }
    }

    private func dismissPendingPermissionPrompts() {
        let pending = pendingPermissionPrompts
        pendingPermissionPrompts.removeAll()
        for (_, (alert, complete)) in pending {
            alert.window.sheetParent?.endSheet(alert.window, returnCode: .cancel)
            complete(.deny)
        }
    }

    func promptPagePermission(_ kinds: [BrowserPermissionKind], origin requestedOrigin: WKSecurityOrigin,
                                      frame: WKFrameInfo,
                                      complete: @escaping (WKPermissionDecision) -> Void) {
        let capability = kinds.map(\.title).joined(separator: " and ")
        guard !isTornDown, pendingPermissionPrompts.isEmpty, let window = webView.window,
              let pageURL = webView.url, browserAuthority.documentID != nil,
              let origin = NativeBrowserAuthority.origin(of: pageURL),
              Self.browserSecurityOrigin(requestedOrigin) == origin,
              Self.browserSecurityOrigin(frame.securityOrigin) == origin,
              frame.request.url.flatMap(NativeBrowserAuthority.origin) == origin else {
            navigationIssue = "\(capability) needs a visible, same-site browser page."
            complete(.deny)
            return
        }
        let needsHumanControl = browserAuthority.run != nil && !browserAuthority.isUserInControl
        if needsHumanControl { noteBrowserNeedsUser() }
        guard let documentID = browserAuthority.documentID else { complete(.deny); return }
        let decisions = kinds.map { permission(for: origin, kind: $0) }
        if decisions.contains(.deny) { complete(.deny); return }
        if mayReuseSavedSiteAllow && decisions.allSatisfy({ $0 == .allow }) { complete(.grant); return }
        let alert = NSAlert()
        alert.messageText = "Allow \(capability)?"
        alert.informativeText = "\(origin) requests \(capability.lowercased()). \(permissionDuration)"
        BrowserDecisionAlert.configure(alert, allow: "Allow", deny: "Deny")
        let id = UUID(), epoch = browserTransferReviewEpoch
        pendingPermissionPrompts[id] = (alert, complete)
        BrowserDecisionAlert.beginSheet(alert, for: window) { [weak self] response in
            guard let self, let (_, finish) = self.pendingPermissionPrompts.removeValue(forKey: id) else { return }
            let valid = !self.isTornDown && self.browserTransferReviewEpoch == epoch &&
                self.browserAuthority.documentID == documentID && self.webView.url == pageURL
            if valid {
                if self.browserAuthority.run != nil { self.takeOverBrowser() }
                for kind in kinds {
                    self.rememberPermission(response == .alertFirstButtonReturn ? .allow : .deny, for: origin, kind: kind)
                }
            }
            finish(valid && response == .alertFirstButtonReturn ? .grant : .deny)
        }
    }

    func systemLocationFailure() -> Int? {
        switch locationAuthorizationStatus() {
        case .authorizedAlways, .authorizedWhenInUse:
            guard locationServicesEnabled() else {
                noteSystemLocationFailure(2)
                return 2
            }
            return nil
        default:
            noteSystemLocationFailure(1)
            return 1
        }
    }

    func noteSystemLocationFailure(_ code: Int) {
        navigationIssue = code == 2
            ? "Location is unavailable. Check System Settings → Privacy & Security → Location Services"
            : "Fusion needs location permission in System Settings → Privacy & Security → Location Services"
    }

    private func presentPageDialog(kind: String, message: String, frame: WKFrameInfo? = nil,
                                   resolve: @escaping (Bool, String?) -> Void) {
        let safeMessage = Self.boundedPageText(message, bytes: 512)
        let sensitiveTerms = ["password", "passcode", "captcha", "verification code", "one-time",
            "one time", "security code", "credit card", "payment", "card number", "cvv",
            "two-factor", "2fa", "mfa", "authentication", "otp"]
        let requiresUser = message.utf8.count > 512 ||
            sensitiveTerms.contains { message.localizedCaseInsensitiveContains($0) } ||
            message.range(of: #"\bpin\b"#, options: [.regularExpression, .caseInsensitive]) != nil
        let topOrigin = webView.url.flatMap(NativeBrowserAuthority.origin)
        let frameOrigin = frame.flatMap(Self.browserFrameOrigin)
        let agentFrame = frame?.isMainFrame == true && frameOrigin != nil && frameOrigin == topOrigin
        guard !isTornDown, pendingBrowserDialog == nil,
              let documentID = browserAuthority.documentID,
              let window = webView.window else {
            navigationIssue = "Page \(kind) needs a visible browser window: \(safeMessage)"
            resolve(false, nil)
            return
        }
        let alert = NSAlert()
        alert.messageText = "Page \(kind) from \(frameOrigin ?? (frame == nil ? "this page" : "an embedded page"))"
        alert.informativeText = safeMessage
        if kind == "alert" { alert.addButton(withTitle: "OK") }
        else { BrowserDecisionAlert.configure(alert, allow: "Allow", deny: "Cancel") }
        let field: NSTextField?
        if kind == "prompt" {
            let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
            alert.accessoryView = input
            field = input
        } else { field = nil }
        let id = UUID()
        pendingBrowserDialog = PendingBrowserDialog(id: id, kind: kind, message: safeMessage,
            requiresUser: requiresUser,
            documentID: documentID, runID: agentFrame ? browserAuthority.run?.id : nil,
            ownerRunID: browserAuthority.pending?.run.id, alert: alert, resolve: resolve)
        let onResponse: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self, let current = self.pendingBrowserDialog, current.id == id else { return }
            self.pendingBrowserDialog = nil
            let approved = response == .alertFirstButtonReturn
            current.resolve(approved, approved ? field?.stringValue : nil)
        }
        if kind == "alert" { alert.beginSheetModal(for: window, completionHandler: onResponse) }
        else { BrowserDecisionAlert.beginSheet(alert, for: window, completion: onResponse) }
        if browserAuthority.pending != nil { browserDOM.notePendingDialog() }
    }

    private static func browserFrameOrigin(_ frame: WKFrameInfo) -> String? {
        if let origin = frame.request.url.flatMap(NativeBrowserAuthority.origin) { return origin }
        return browserSecurityOrigin(frame.securityOrigin)
    }

    private static func browserSecurityOrigin(_ security: WKSecurityOrigin) -> String? {
        let scheme = security.protocol.lowercased(), host = security.host.lowercased()
        guard ["http", "https"].contains(scheme), !host.isEmpty else { return nil }
        let formattedHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        let port = security.port == 0 ? "" : ":\(security.port)"
        return URL(string: "\(scheme)://\(formattedHost)\(port)").flatMap(NativeBrowserAuthority.origin)
    }

    var permissionDuration: String {
        isAgentOwned ? "This choice applies to this private tab." : "This choice is remembered for this site."
    }

    func permission(for origin: String, kind: BrowserPermissionKind) -> BrowserSiteDecision? {
        if isAgentOwned { return privateDecisions[origin]?[kind] }
        return sitePreferences.decision(for: origin, kind: kind, profileID: profileID)
    }

    func rememberPermission(_ decision: BrowserSiteDecision, for origin: String, kind: BrowserPermissionKind) {
        if isAgentOwned {
            privateDecisions[origin, default: [:]][kind] = decision
        } else {
            sitePreferences.setDecision(decision, for: origin, kind: kind, profileID: profileID)
        }
    }

    init(paneID: UUID, profileID: String = "default", sitePreferences: BrowserSitePreferences = .shared,
         isAgentOwned: Bool = false) {
        self.paneID = paneID
        self.profileID = profileID
        self.sitePreferences = sitePreferences
        self.isAgentOwned = isAgentOwned
        self.dataMode = isAgentOwned ? .private : sitePreferences.dataMode(for: profileID)

        let config = WKWebViewConfiguration()
        config.websiteDataStore = isAgentOwned ? .nonPersistent() : sitePreferences.websiteDataStore(for: profileID)
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
#if DEBUG && !FUSION_RELEASE_BUILD
        NativeTestWebKitNetwork.configure(config)
#endif

        let webView = WKWebView(frame: .zero, configuration: config)
        self.webView = webView
        self.performPageFind = { query, configuration, completion in
            webView.find(query, configuration: configuration) { result in
                completion(result.matchFound)
            }
        }
        self.performHistoryNavigation = { item in
            guard Self.permitsFixtureNavigation(to: item.url) else { return nil }
            return webView.go(to: item)
        }
        self.performAgentReload = { url in
            guard Self.permitsFixtureNavigation(to: url) else { return nil }
            return webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
        }
        self.performWakeReadyCheck = { complete in
            webView.evaluateJavaScript("document.readyState") { result, error in
                MainActor.assumeIsolated {
                    let state = result as? String
                    complete(error == nil && (state == "interactive" || state == "complete"))
                }
            }
        }
        self.webView.allowsMagnification = false
        self.webView.pageZoom = 1.0

        super.init()

        self.webView.navigationDelegate = self
        self.webView.uiDelegate = self
        browserNotifications = BrowserNotificationBridge(session: self)
        browserNotifications?.install(on: self.webView.configuration.userContentController)
        browserLocation = BrowserLocationBridge(session: self)
        browserLocation?.install(on: self.webView.configuration.userContentController)
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.browserDidWake() }
        }

        setupKVO()
        browserInputMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown]) { [weak self] event in
            guard let self, !self.isTornDown, let window = self.webView.window,
                  event.window === window else { return event }
            let target: NSView?
            if event.type == .keyDown { target = window.firstResponder as? NSView }
            else if let content = window.contentView {
                target = content.hitTest(content.convert(event.locationInWindow, from: nil))
            } else { target = nil }
            guard let target, target === self.webView || target.isDescendant(of: self.webView) else { return event }
            self.recordBrowserHumanInput()
            return event
        }
    }

    private func setupKVO() {
        kvoObservations.append(
            webView.observe(\.canGoBack, options: [.new]) { [weak self] wv, _ in
                Task { @MainActor [weak self] in
                    guard let self, !self.isTornDown else { return }
                    self.canGoBack = wv.canGoBack
                }
            }
        )
        kvoObservations.append(
            webView.observe(\.canGoForward, options: [.new]) { [weak self] wv, _ in
                Task { @MainActor [weak self] in
                    guard let self, !self.isTornDown else { return }
                    self.canGoForward = wv.canGoForward
                }
            }
        )
        kvoObservations.append(
            webView.observe(\.isLoading, options: [.new]) { [weak self] wv, _ in
                Task { @MainActor [weak self] in
                    guard let self, !self.isTornDown else { return }
                    self.isLoading = wv.isLoading
                    self.settleDownloadConversionIfReady()
                }
            }
        )
        kvoObservations.append(
            webView.observe(\.estimatedProgress, options: [.new]) { [weak self] wv, _ in
                Task { @MainActor [weak self] in
                    guard let self, !self.isTornDown else { return }
                    self.estimatedProgress = wv.estimatedProgress
                }
            }
        )
        kvoObservations.append(
            webView.observe(\.title, options: [.new]) { [weak self] wv, _ in
                Task { @MainActor [weak self] in
                    guard let self, !self.isTornDown else { return }
                    self.title = wv.title
                }
            }
        )
        kvoObservations.append(
            webView.observe(\.url, options: [.new]) { [weak self] wv, _ in
                // WKWebView is a main-thread-only object. Handle each notification
                // in that same turn; an async hop can erase A→B→A SPA transitions.
                MainActor.assumeIsolated {
                    guard let self, !self.isTornDown else { return }
                    self.currentURL = wv.url
                    if self.downloadConversion?.converted == true, wv.url == self.downloadConversion?.renderedURL {
                        self.settleDownloadConversionIfReady()
                    } else {
                        if self.isBrowserDocumentAvailable { self.invalidateDownloadConversionOwnership() }
                        self.invalidateBrowserDocument(to: wv.url)
                    }
                    if let urlString = wv.url?.absoluteString, !urlString.isEmpty, urlString != "about:blank" {
                        self.addressInput = urlString
                    }
                }
            }
        )
    }

    func navigate(to input: String, asAgent: Bool = false) {
        guard !isTornDown else { return }
        switch BrowserSearchEngine.current.resolve(input) {
        case .success(let validURL):
            guard Self.permitsFixtureNavigation(to: validURL) else { return }
            if !asAgent {
                userNavigatedAddress = validURL
                if !isAgentOwned { onUserNavigation?() }
            }
            navigationIssue = nil
            addressInput = validURL.absoluteString
            isBrowserDocumentAvailable = false
            invalidateDownloadConversionOwnership()
            invalidateBrowserDocument(to: validURL)
            cancelCurrentBrowserRun()
            issuedNavigation = webView.load(URLRequest(url: validURL))
            currentNavigation = issuedNavigation
        case .failure(let violation):
            navigationIssue = violation.localizedDescription
        }
    }

    func goBack() {
        guard !isTornDown, webView.canGoBack,
              Self.permitsFixtureNavigation(to: webView.backForwardList.backItem?.url) else { return }
        userNavigatedAddress = webView.backForwardList.backItem?.url
        isBrowserDocumentAvailable = false
        invalidateDownloadConversionOwnership()
        invalidateBrowserDocument(to: webView.backForwardList.backItem?.url)
        cancelCurrentBrowserRun()
        issuedNavigation = webView.goBack()
        currentNavigation = issuedNavigation
    }

    func goForward() {
        guard !isTornDown, webView.canGoForward,
              Self.permitsFixtureNavigation(to: webView.backForwardList.forwardItem?.url) else { return }
        userNavigatedAddress = webView.backForwardList.forwardItem?.url
        isBrowserDocumentAvailable = false
        invalidateDownloadConversionOwnership()
        invalidateBrowserDocument(to: webView.backForwardList.forwardItem?.url)
        cancelCurrentBrowserRun()
        issuedNavigation = webView.goForward()
        currentNavigation = issuedNavigation
    }

    var historyItems: [WKBackForwardListItem] {
        webView.backForwardList.backList +
            (webView.backForwardList.currentItem.map { [$0] } ?? []) +
            webView.backForwardList.forwardList
    }

    func goToHistory(_ item: WKBackForwardListItem) {
        guard !isTornDown, historyItems.contains(where: { $0 === item }),
              case .success = LocalPreviewURLPolicy.validate(item.url),
              Self.permitsFixtureNavigation(to: item.url) else { return }
        userNavigatedAddress = item.url
        isBrowserDocumentAvailable = false
        invalidateDownloadConversionOwnership()
        invalidateBrowserDocument(to: item.url)
        cancelCurrentBrowserRun()
        issuedNavigation = webView.go(to: item)
        currentNavigation = issuedNavigation
    }

    func reload() {
        guard !isTornDown else { return }
        navigationIssue = nil
        if let url = webView.url, url.absoluteString != "about:blank" {
            guard Self.permitsFixtureNavigation(to: url) else { return }
            userNavigatedAddress = url
            crashRecoveryAttempts.remove(url)
            isBrowserDocumentAvailable = false
            invalidateDownloadConversionOwnership()
            invalidateBrowserDocument(to: webView.url)
            cancelCurrentBrowserRun()
            issuedNavigation = webView.reload()
            currentNavigation = issuedNavigation
        } else {
            navigate(to: addressInput)
        }
    }

    func stopLoading() {
        guard !isTornDown else { return }
        invalidateDownloadConversionOwnership()
        cancelCurrentBrowserRun()
        webView.stopLoading()
        isLoading = false
    }

    private static func permitsFixtureNavigation(to url: URL?) -> Bool {
        #if DEBUG && !FUSION_RELEASE_BUILD
        NativeTestWebKitNetwork.permitsNavigation(to: url)
        #else
        true
        #endif
    }

    // MARK: - Find in Page

    @discardableResult
    func showFind() -> Bool {
        guard canShowFind else { return false }
        let wasPresented = isFindPresented
        isFindPresented = true
        let trimmed = findQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if !wasPresented && !trimmed.isEmpty {
            executeFind(trimmed, backwards: false)
        }
        return true
    }

    func hideFind() {
        guard isFindPresented || !findQuery.isEmpty || findMatchFound != nil else { return }
        isFindPresented = false
        clearFindHighlights()
    }

    func findNext() {
        guard canFindNextOrPrevious else { return }
        let trimmed = findQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        executeFind(trimmed, backwards: false)
    }

    func findPrevious() {
        guard canFindNextOrPrevious else { return }
        let trimmed = findQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        executeFind(trimmed, backwards: true)
    }

    func updateFindQuery(_ newQuery: String) {
        findQuery = newQuery
        currentFindRequestID = nil
        findMatchFound = nil
        let trimmed = newQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            clearFindHighlights()
        } else if isFindPresented {
            executeFind(trimmed, backwards: false)
        }
    }

    func clearFindHighlights() {
        currentFindRequestID = nil
        findMatchFound = nil
        guard !isTornDown else { return }
        let config = WKFindConfiguration()
        performPageFind("", config) { _ in }
    }

    private func executeFind(_ query: String, backwards: Bool = false) {
        guard !isTornDown, isFindPresented else { return }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            clearFindHighlights()
            return
        }
        let config = WKFindConfiguration()
        config.backwards = backwards
        config.wraps = true
        config.caseSensitive = false
        let requestID = UUID()
        let documentID = findDocumentID
        currentFindRequestID = requestID
        findMatchFound = nil
        performPageFind(trimmed, config) { [weak self] matchFound in
            guard let self, !self.isTornDown, self.isFindPresented,
                  self.currentFindRequestID == requestID,
                  self.findDocumentID == documentID,
                  self.findQuery.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed
            else { return }
            self.findMatchFound = matchFound
        }
    }

    func tearDown() {
        #if FUSION_QA_PROFILE && !FUSION_VISUAL_QA_PROFILE && !FUSION_CHATGPT_CATALOG_QA
        NativeBrowserRendererPIDDiagnostic.clear(paneID: paneID)
        #endif
        guard !isTornDown else { return }
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        wakeObserver = nil
        if let browserInputMonitor { NSEvent.removeMonitor(browserInputMonitor) }
        browserInputMonitor = nil
        browserTransferReviewEpoch += 1
        revokeAgentTransferSource()
        dismissPendingBrowserDialog()
        dismissPendingUploadPanels()
        dismissPendingPermissionPrompts()
        browserNotifications?.remove(from: webView.configuration.userContentController)
        browserLocation?.remove(from: webView.configuration.userContentController)
        browserDownloads?.cancelAll()
        hideFind()
        findQuery = ""
        currentFindRequestID = nil
        findDocumentID = UUID()
        isTornDown = true
        hasExplicitBrowserControl = false
        pendingHistoryTraversal = nil
        isBrowserDocumentAvailable = false
        browserAuthority.close()
        browserSnapshotOwner = nil
        browserDOM.invalidate()
        invalidateDownloadConversionOwnership()
        currentNavigation = nil
        issuedNavigation = nil
        awaitingNavigationStart = false
        hasPendingPolicyCancellation = false
        for obs in kvoObservations {
            obs.invalidate()
        }
        kvoObservations.removeAll()
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.loadHTMLString("", baseURL: nil)
    }

    func invalidateBrowserDocument(to url: URL?) {
        #if FUSION_QA_PROFILE && !FUSION_VISUAL_QA_PROFILE && !FUSION_CHATGPT_CATALOG_QA
        NativeBrowserRendererPIDDiagnostic.clear(paneID: paneID)
        #endif
        wakeEpoch = UUID()
        wakeCheckURL = nil
        browserTransferReviewEpoch += 1
        dismissPendingBrowserDialog()
        dismissPendingUploadPanels()
        dismissPendingPermissionPrompts()
        browserNotifications?.cancelPending()
        browserAuthority.navigationStarted(to: url)
        if browserAuthority.grant == nil { hasExplicitBrowserControl = false }
        browserDownloads?.cancelAgentTransfers()
        if browserAuthority.run == nil {
            revokeAgentTransferSource()
        }
        browserSnapshotOwner = nil
        browserDOM.invalidate()
        currentFindRequestID = nil
        findDocumentID = UUID()
        findMatchFound = nil
    }

    private func invalidateFindAfterNavigationFailure() {
        findDocumentID = UUID()
        clearFindHighlights()
    }

    func cancelCurrentBrowserRun() {
        if let run = browserAuthority.run { cancelBrowserAgentRun(run) }
        // Native address/history controls begin an explicitly human navigation.
        revokedAgentTransferUntil = nil
    }

    /// A settled history/fragment navigation may emit no didFinish callback.
    /// Snapshot admission creates fresh document identity; the isolated renderer
    /// additionally binds refs to its actual Document, including same-URL reloads.
    func refreshSettledBrowserDocument() {
        guard !isTornDown, isBrowserDocumentAvailable, !webView.isLoading,
              !awaitingNavigationStart, issuedNavigation == nil,
              let url = webView.url, browserAuthority.documentURL != url else { return }
        browserAuthority.documentSettled(at: url)
        #if FUSION_QA_PROFILE && !FUSION_VISUAL_QA_PROFILE && !FUSION_CHATGPT_CATALOG_QA
        NativeBrowserRendererPIDDiagnostic.record(session: self)
        #endif
    }

    func stopBrowserAgentAccess(cancellingConsent: Bool = true) {
        #if FUSION_QA_PROFILE && !FUSION_VISUAL_QA_PROFILE && !FUSION_CHATGPT_CATALOG_QA
        NativeBrowserRendererPIDDiagnostic.clear(paneID: paneID)
        #endif
        browserTransferReviewEpoch += 1
        if cancellingConsent { agentNavigationConsent?.cancel() }
        agentNavigationConsent = nil
        revokeAgentTransferSource()
        dismissPendingBrowserDialog()
        dismissPendingUploadPanels()
        dismissPendingPermissionPrompts()
        browserNotifications?.cancelPending()
        browserDownloads?.cancelAgentTransfers()
        browserAuthority.revoke()
        hasExplicitBrowserControl = false
        browserSnapshotOwner = nil
        browserDOM.invalidate()
    }

    @discardableResult func allowBrowserAgentOnCurrentSite(tabScoped: Bool = false) throws -> NativeBrowserAuthority.Grant {
        refreshSettledBrowserDocument()
        guard !isTornDown, isBrowserDocumentAvailable, !awaitingNavigationStart,
              issuedNavigation == nil, !webView.isLoading, webView.url == browserAuthority.documentURL else { throw NativeBrowserAuthority.Failure.unavailable }
        revokeAgentTransferSource()
        return try browserAuthority.allowCurrentSite(tabScoped: tabScoped)
    }

    func captureBrowserAgentTarget(transferApprovalOwner: NativeBrowserAuthority.TransferApprovalOwner? = nil) throws -> NativeBrowserSendTarget {
        refreshSettledBrowserDocument()
        return try NativeBrowserSendTarget(session: self, transferApprovalOwner: transferApprovalOwner)
    }

    func beginBrowserAgentRun(transferApprovalOwner: NativeBrowserAuthority.TransferApprovalOwner? = nil,
                              prerequisite: NativeBrowserPublicationPermit? = nil) throws -> NativeBrowserAuthority.Run {
        refreshSettledBrowserDocument()
        guard !isTornDown, isBrowserDocumentAvailable, !awaitingNavigationStart,
              issuedNavigation == nil, !webView.isLoading, webView.url == browserAuthority.documentURL else { throw NativeBrowserAuthority.Failure.unavailable }
        revokeAgentTransferSource()
        let run = try browserAuthority.beginRun(transferApprovalOwner: transferApprovalOwner, prerequisite: prerequisite)
        rendererRecoveryReport = nil
        rendererTerminationObserver = nil
        #if FUSION_QA_PROFILE && !FUSION_VISUAL_QA_PROFILE && !FUSION_CHATGPT_CATALOG_QA
        NativeBrowserRendererPIDDiagnostic.record(session: self)
        #endif
        return run
    }

    func cancelBrowserAgentRun(_ run: NativeBrowserAuthority.Run) {
        guard browserAuthority.run == run else { return }
        #if FUSION_QA_PROFILE && !FUSION_VISUAL_QA_PROFILE && !FUSION_CHATGPT_CATALOG_QA
        NativeBrowserRendererPIDDiagnostic.clear(paneID: paneID)
        #endif
        browserTransferReviewEpoch += 1
        browserAuthority.cancel(run)
        rendererRecoveryReport = nil
        rendererTerminationObserver = nil
        revokeAgentTransferSource()
        browserDownloads?.cancelAgentTransfers()
        if pendingBrowserDialog?.ownerRunID == run.id {
            dismissPendingBrowserDialog()
        }
        dismissPendingUploadPanels()
        dismissPendingPermissionPrompts()
        browserNotifications?.cancelPending()
        browserSnapshotOwner = nil
        browserDOM.invalidate()
    }

    struct BrowserSnapshot: Sendable {
        let documentID: UUID
        let page: NativeBrowserDOMSnapshot
        let publicationPermit: NativeBrowserPublicationPermit
    }

    struct BrowserClickReceipt: Sendable {
        let documentID: UUID
        let ref: String
        let publicationPermit: NativeBrowserPublicationPermit
    }

    struct BrowserWaitReceipt: Sendable {
        let matched: Bool
        let publicationPermit: NativeBrowserPublicationPermit
    }

    func browserSnapshot(for run: NativeBrowserAuthority.Run) async throws -> BrowserSnapshot {
        try Task.checkCancellation()
        guard browserAuthority.run == run, browserAuthority.grant == run.grant,
              let runPermit = try? browserAuthority.runPublicationPermit(for: run),
              runPermit.authorize() else {
            throw NativeBrowserAuthority.Failure.staleRun
        }
        if let dialog = pendingBrowserDialog, dialog.runID != run.id {
            noteBrowserNeedsUser()
            throw NativeBrowserDOMEngineError.needsUser
        }
        if let dialog = pendingBrowserDialog, dialog.documentID == browserAuthority.documentID,
           dialog.runID == run.id, let ticket = browserAuthority.pending,
           ticket.run == run, ticket.documentID == dialog.documentID,
           webView.url == ticket.url, browserAuthority.documentURL == ticket.url,
           !webView.isLoading, isBrowserAgentVisible() {
            browserDOM.retireControlRefsPreservingAction()
            browserSnapshotOwner = (run.id, ticket.documentID)
            let page = NativeBrowserDOMSnapshot(documentID: ticket.documentID.uuidString.lowercased(),
                origin: NativeBrowserAuthority.origin(of: ticket.url) ?? run.grant.origin, url: ticket.url.absoluteString, title: "Page dialog",
                text: "", controls: [], dialog: browserDialogSnapshot)
            return BrowserSnapshot(documentID: ticket.documentID, page: page,
                publicationPermit: runPermit)
        }
        guard browserAuthority.pending == nil else { throw NativeBrowserAuthority.Failure.busy }
        refreshSettledBrowserDocument()
        if pendingBrowserDialog == nil, let current = webView.url,
           current == browserAuthority.documentURL, !webView.isLoading {
            browserAuthority.documentSettled(at: current)
        }
        let ticket = try browserAuthority.begin(.snapshot, for: run, actualURL: webView.url, isLoading: webView.isLoading)
        let authority = browserAuthority
        defer { browserDOM.finishAfterActionDrains { authority.finish(ticket) } }
        browserSnapshotOwner = nil
        let page: NativeBrowserDOMSnapshot
        if let dialog = pendingBrowserDialog, dialog.documentID == ticket.documentID,
           dialog.runID == run.id {
            browserDOM.retireControlRefsPreservingAction()
            page = NativeBrowserDOMSnapshot(documentID: ticket.documentID.uuidString.lowercased(),
                origin: NativeBrowserAuthority.origin(of: ticket.url) ?? run.grant.origin, url: ticket.url.absoluteString, title: "Page dialog",
                text: "", controls: [], dialog: browserDialogSnapshot)
        } else {
            page = try await browserDOM.snapshot(expectedURL: ticket.url, allowCrossSiteLink: run.grant.tabScoped)
        }
        try Task.checkCancellation()
        guard browserAuthority.mayPublish(ticket, actualURL: webView.url, isLoading: webView.isLoading) else {
            throw NativeBrowserAuthority.Failure.staleDocument
        }
        browserSnapshotOwner = (run.id, ticket.documentID)
        return BrowserSnapshot(documentID: ticket.documentID, page: page,
                               publicationPermit: try browserAuthority.publicationPermit(for: ticket))
    }

    /// Success means the fixed DOM action was invoked. It does not prove that
    /// navigation, a request or any later effect completed.
    @discardableResult func browserClick(ref: String, documentID: UUID, for run: NativeBrowserAuthority.Run) async throws -> BrowserClickReceipt {
        try Task.checkCancellation()
        if pendingBrowserDialog != nil { throw NativeBrowserDOMEngineError.dialogPending }
        try requireBrowserSnapshot(documentID: documentID, for: run)
        let ticket = try browserAuthority.begin(.click, for: run, document: documentID,
                                               actualURL: webView.url, isLoading: webView.isLoading)
        let authority = browserAuthority
        defer { browserDOM.finishAfterActionDrains { authority.finish(ticket) } }
        try beginBrowserAgentTransferSource(for: ticket)
        try await browserDOM.click(ref: ref, expectedURL: ticket.url, allowCrossSiteLink: run.grant.tabScoped)
        consumeBrowserSnapshot(documentID: documentID, for: run)
        try Task.checkCancellation()
        guard browserAuthority.mayPublish(ticket, actualURL: webView.url, isLoading: webView.isLoading) else {
            throw NativeBrowserAuthority.Failure.staleRun
        }
        return BrowserClickReceipt(documentID: documentID, ref: ref,
                                   publicationPermit: try browserAuthority.publicationPermit(for: ticket))
    }

    func browserUpload(ref: String, documentID: UUID, for run: NativeBrowserAuthority.Run) async throws -> NativeBrowserPublicationPermit {
        try Task.checkCancellation()
        if pendingBrowserDialog != nil { throw NativeBrowserDOMEngineError.dialogPending }
        try requireBrowserSnapshot(documentID: documentID, for: run)
        guard agentUpload == nil, pendingUploadPanels.isEmpty, isBrowserAgentVisible() else {
            throw NativeBrowserAuthority.Failure.busy
        }
        let ticket = try browserAuthority.begin(.upload, for: run, document: documentID,
            actualURL: webView.url, isLoading: webView.isLoading)
        let authority = browserAuthority
        defer {
            if agentUpload?.requestID == ticket.id {
                if pendingAgentUploads.values.contains(ticket.id) { dismissPendingUploadPanels() }
                agentUpload = nil
            }
            browserDOM.finishAfterActionDrains { authority.finish(ticket) }
        }
        try beginBrowserAgentTransferSource(for: ticket)
        guard let source = agentTransferSource else { throw NativeBrowserAuthority.Failure.staleRun }
        agentUpload = AgentUpload(requestID: ticket.id)
        try await browserDOM.openUpload(ref: ref, expectedURL: ticket.url)
        defer { consumeBrowserSnapshot(documentID: documentID, for: run) }
        // WebKit can deliver the chooser delegate after acknowledging the click.
        let chooserDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while agentUpload?.opened == false && ContinuousClock.now < chooserDeadline {
            try Task.checkCancellation()
            try browserAuthority.requireAgentControl()
            guard canContinueBrowserAgentTransfer(source) else { throw NativeRuntimeError.cancelled }
            try await Task.sleep(for: .milliseconds(25))
        }
        guard agentUpload?.opened == true else { throw BrowserUploadFailure.chooserUnavailable }
        try await waitForBrowserAgentTransfer(source)
        guard agentUpload?.approved == true else { throw BrowserUploadFailure.notApproved }
        try Task.checkCancellation()
        guard isBrowserAgentVisible(),
              browserAuthority.mayPublish(ticket, actualURL: webView.url, isLoading: webView.isLoading) else {
            throw NativeBrowserAuthority.Failure.staleDocument
        }
        return try browserAuthority.publicationPermit(for: ticket)
    }

    @discardableResult func browserFill(ref: String, text: String, documentID: UUID, for run: NativeBrowserAuthority.Run) async throws -> BrowserClickReceipt {
        try Task.checkCancellation()
        if pendingBrowserDialog != nil { throw NativeBrowserDOMEngineError.dialogPending }
        try requireBrowserSnapshot(documentID: documentID, for: run)
        let ticket = try browserAuthority.begin(.fill, for: run, document: documentID,
                                               actualURL: webView.url, isLoading: webView.isLoading)
        let authority = browserAuthority
        defer { browserDOM.finishAfterActionDrains { authority.finish(ticket) } }
        try beginBrowserAgentTransferSource(for: ticket)
        try await browserDOM.fill(ref: ref, text: text, expectedURL: ticket.url)
        consumeBrowserSnapshot(documentID: documentID, for: run)
        try Task.checkCancellation()
        guard browserAuthority.mayPublish(ticket, actualURL: webView.url, isLoading: webView.isLoading) else {
            throw NativeBrowserAuthority.Failure.staleRun
        }
        return BrowserClickReceipt(documentID: documentID, ref: ref,
                                   publicationPermit: try browserAuthority.publicationPermit(for: ticket))
    }

    @discardableResult func browserSelectOption(ref: String, optionRef: String, documentID: UUID, for run: NativeBrowserAuthority.Run) async throws -> BrowserClickReceipt {
        try Task.checkCancellation()
        if pendingBrowserDialog != nil { throw NativeBrowserDOMEngineError.dialogPending }
        try requireBrowserSnapshot(documentID: documentID, for: run)
        let ticket = try browserAuthority.begin(.selectOption, for: run, document: documentID,
                                               actualURL: webView.url, isLoading: webView.isLoading)
        let authority = browserAuthority
        defer { browserDOM.finishAfterActionDrains { authority.finish(ticket) } }
        try beginBrowserAgentTransferSource(for: ticket)
        try await browserDOM.selectOption(ref: ref, optionRef: optionRef, expectedURL: ticket.url)
        consumeBrowserSnapshot(documentID: documentID, for: run)
        try Task.checkCancellation()
        guard browserAuthority.mayPublish(ticket, actualURL: webView.url, isLoading: webView.isLoading) else {
            throw NativeBrowserAuthority.Failure.staleRun
        }
        return BrowserClickReceipt(documentID: documentID, ref: ref,
                                   publicationPermit: try browserAuthority.publicationPermit(for: ticket))
    }

    func requireBrowserSnapshot(
        documentID: UUID,
        for run: NativeBrowserAuthority.Run
    ) throws {
        guard browserSnapshotOwner?.runID == run.id,
              browserSnapshotOwner?.documentID == documentID else {
            throw NativeBrowserAuthority.Failure.staleDocument
        }
    }

    /// Mutation refs are one-shot. Renderer invalidation happens only after the
    /// fixed action returned success, which means synchronous activation or
    /// replacement was already submitted. Cancellation after that point cannot
    /// make the ref reusable or invite an automatic retry.
    func consumeBrowserSnapshot(
        documentID: UUID,
        for run: NativeBrowserAuthority.Run
    ) {
        guard browserSnapshotOwner?.runID == run.id,
              browserSnapshotOwner?.documentID == documentID else { return }
        browserSnapshotOwner = nil
        browserDOM.invalidate()
    }

    func browserScroll(deltaX: Int, deltaY: Int, documentID: UUID, for run: NativeBrowserAuthority.Run) async throws -> NativeBrowserPublicationPermit {
        try Task.checkCancellation()
        if pendingBrowserDialog != nil { throw NativeBrowserDOMEngineError.dialogPending }
        let ticket = try browserAuthority.begin(.scroll, for: run, document: documentID,
                                               actualURL: webView.url, isLoading: webView.isLoading)
        let authority = browserAuthority
        defer { browserDOM.finishAfterActionDrains { authority.finish(ticket) } }
        try beginBrowserAgentTransferSource(for: ticket)
        try await browserDOM.scroll(deltaX: deltaX, deltaY: deltaY, expectedURL: ticket.url)
        try Task.checkCancellation()
        guard browserAuthority.mayPublish(ticket, actualURL: webView.url, isLoading: webView.isLoading) else {
            throw NativeBrowserAuthority.Failure.staleRun
        }
        return try browserAuthority.publicationPermit(for: ticket)
    }

    /// Waits only for exact text that would be visible in this inspected
    /// document's bounded semantic snapshot. It neither refreshes the snapshot
    /// nor replaces its opaque control references.
    func browserWaitForText(
        _ text: String,
        timeoutMs: Int,
        documentID: UUID,
        for run: NativeBrowserAuthority.Run
    ) async throws -> BrowserWaitReceipt {
        try Task.checkCancellation()
        if pendingBrowserDialog != nil { throw NativeBrowserDOMEngineError.dialogPending }
        let ticket = try browserAuthority.begin(.wait, for: run, document: documentID,
                                               actualURL: webView.url, isLoading: webView.isLoading)
        defer { browserAuthority.finish(ticket) }
        let matched = try await browserDOM.waitForText(
            text, timeoutMs: timeoutMs, expectedURL: ticket.url
        )
        try Task.checkCancellation()
        guard browserAuthority.mayPublish(ticket, actualURL: webView.url, isLoading: webView.isLoading) else {
            throw NativeBrowserAuthority.Failure.staleDocument
        }
        return BrowserWaitReceipt(
            matched: matched,
            publicationPermit: try browserAuthority.publicationPermit(for: ticket)
        )
    }

    /// Select the retained history item, never a model-supplied destination. Human
    /// Back is a takeover action and intentionally uses a separate entry point.
    func browserNavigateBack(documentID: UUID, for run: NativeBrowserAuthority.Run) async throws -> NativeBrowserPublicationPermit {
        try await browserNavigateHistory(.back, documentID: documentID, for: run)
    }

    /// Select the retained forward item created by an earlier Back traversal. Human
    /// Forward is a takeover action and intentionally uses a separate entry point.
    func browserNavigateForward(documentID: UUID, for run: NativeBrowserAuthority.Run) async throws -> NativeBrowserPublicationPermit {
        try await browserNavigateHistory(.forward, documentID: documentID, for: run)
    }

    /// Refresh the exact visible URL with a new GET. This never accepts a
    /// model-supplied URL or replays a prior form-submission request.
    func browserReload(documentID: UUID, for run: NativeBrowserAuthority.Run) async throws -> NativeBrowserPublicationPermit {
        try Task.checkCancellation()
        if pendingBrowserDialog != nil { throw NativeBrowserDOMEngineError.dialogPending }
        let ticket = try browserAuthority.begin(.reload, for: run, document: documentID,
                                               actualURL: webView.url, isLoading: webView.isLoading)
        let authority = browserAuthority
        defer { browserDOM.finishAfterActionDrains { authority.finish(ticket) } }
        try await browserDOM.validateRevision(expectedURL: ticket.url)
        try beginBrowserAgentTransferSource(for: ticket, requestedURL: ticket.url)
        let permit = try browserAuthority.publicationPermit(for: ticket)
        navigationIssue = nil
        addressInput = ticket.url.absoluteString
        isBrowserDocumentAvailable = false
        invalidateDownloadConversionOwnership()
        invalidateBrowserDocument(to: ticket.url)
        guard let navigation = performAgentReload(ticket.url) else {
            issuedNavigation = nil
            currentNavigation = nil
            awaitingNavigationStart = false
            pendingRedirectURL = nil
            isBrowserDocumentAvailable = true
            browserAuthority.documentSettled(at: ticket.url)
            throw NativeBrowserAuthority.Failure.unavailable
        }
        issuedNavigation = navigation
        currentNavigation = navigation
        return permit
    }

    private enum BrowserHistoryDirection { case back, forward }

    private func browserNavigateHistory(
        _ direction: BrowserHistoryDirection,
        documentID: UUID,
        for run: NativeBrowserAuthority.Run
    ) async throws -> NativeBrowserPublicationPermit {
        try Task.checkCancellation()
        if pendingBrowserDialog != nil { throw NativeBrowserDOMEngineError.dialogPending }
        let ticket = try browserAuthority.begin(.navigate, for: run, document: documentID,
                                               actualURL: webView.url, isLoading: webView.isLoading)
        let authority = browserAuthority
        defer { browserDOM.finishAfterActionDrains { authority.finish(ticket) } }
        let item = direction == .back
            ? webView.backForwardList.backItem
            : webView.backForwardList.forwardItem
        guard let item else { throw NativeBrowserDOMEngineError.noHistory }
        guard case .success = LocalPreviewURLPolicy.validate(item.url),
              run.grant.allows(item.url) else {
            throw NativeBrowserAuthority.Failure.accessRequired
        }
        let sourceItem = webView.backForwardList.currentItem
        let token = try await browserDOM.prepareHistoryTraversal(to: item.url, expectedURL: ticket.url)
        if Task.isCancelled {
            await browserDOM.cancelHistoryTraversal(token)
            throw CancellationError()
        }
        guard browserAuthority.mayPublish(ticket, actualURL: webView.url, isLoading: webView.isLoading),
              !webView.isLoading, browserAuthority.documentID == ticket.documentID,
              browserAuthority.documentURL == ticket.url, webView.url == ticket.url,
              webView.backForwardList.currentItem === sourceItem,
              (direction == .back
                  ? webView.backForwardList.backItem === item
                  : webView.backForwardList.forwardItem === item) else {
            await browserDOM.cancelHistoryTraversal(token)
            throw NativeBrowserAuthority.Failure.staleDocument
        }
        let permit = try browserAuthority.publicationPermit(for: ticket)
        try beginBrowserAgentTransferSource(for: ticket, requestedURL: item.url)
        pendingHistoryTraversal = (token, item.url)
        defer { if pendingHistoryTraversal?.token == token { pendingHistoryTraversal = nil } }
        navigationIssue = nil
        addressInput = item.url.absoluteString
        isBrowserDocumentAvailable = false
        invalidateDownloadConversionOwnership()
        invalidateBrowserDocument(to: item.url)
        guard let navigation = performHistoryNavigation(item) else {
            // Restore the unchanged page before yielding. A human takeover may
            // begin while renderer cleanup awaits, so nothing below the await may
            // write navigation or document state from this failed dispatch.
            issuedNavigation = nil
            currentNavigation = nil
            awaitingNavigationStart = false
            pendingRedirectURL = nil
            addressInput = ticket.url.absoluteString
            isBrowserDocumentAvailable = true
            browserAuthority.documentSettled(at: ticket.url)
            await browserDOM.cancelHistoryTraversal(token)
            throw NativeBrowserAuthority.Failure.unavailable
        }
        issuedNavigation = navigation
        currentNavigation = navigation
        let sameDocument = await browserDOM.completedSameDocumentHistoryTraversal(token)
        if sameDocument, pendingHistoryTraversal?.token == token, !isTornDown,
           permit.authorize(), !webView.isLoading, webView.url == item.url,
           webView.backForwardList.currentItem === item,
           currentNavigation === navigation, issuedNavigation === navigation {
            currentNavigation = nil
            issuedNavigation = nil
            awaitingNavigationStart = false
            pendingRedirectURL = nil
            isBrowserDocumentAvailable = true
            browserAuthority.documentSettled(at: item.url)
        }
        try Task.checkCancellation()
        guard permit.authorize() else { throw NativeBrowserAuthority.Failure.staleRun }
        return permit
    }

    /// An explicit GET within the allowed site. The ordinary navigation method is
    /// human takeover and must not be reused here, because it cancels this run.
    func browserNavigate(to url: URL, documentID: UUID, for run: NativeBrowserAuthority.Run) async throws -> NativeBrowserPublicationPermit {
        try Task.checkCancellation()
        if pendingBrowserDialog != nil { throw NativeBrowserDOMEngineError.dialogPending }
        guard case .success = LocalPreviewURLPolicy.validate(url), url.absoluteString.utf8.count <= 4096,
              run.grant.allows(url) else {
            throw NativeBrowserAuthority.Failure.accessRequired
        }
        if navigationRequiresLocalConsent(url) {
            guard let consent = agentNavigationConsent,
                  await consent.authorize(url, userAddress: userNavigatedAddress),
                  agentNavigationConsent === consent else {
                throw NativeBrowserAuthority.Failure.accessRequired
            }
        }
        let ticket = try browserAuthority.begin(.navigate, for: run, document: documentID,
                                               actualURL: webView.url, isLoading: webView.isLoading)
        let authority = browserAuthority
        defer { browserDOM.finishAfterActionDrains { authority.finish(ticket) } }
        let permit = try browserAuthority.publicationPermit(for: ticket)
        if url == ticket.url {
            invalidateDownloadConversionOwnership()
            invalidateBrowserDocument(to: url)
            refreshSettledBrowserDocument()
            return permit
        }
        var destination = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var current = URLComponents(url: ticket.url, resolvingAgainstBaseURL: false)
        destination?.fragment = nil; current?.fragment = nil
        if destination?.url == current?.url {
            try beginBrowserAgentTransferSource(for: ticket, requestedURL: url)
            try await browserDOM.navigateFragment(to: url, expectedURL: ticket.url)
            try Task.checkCancellation()
            guard permit.authorize() else { throw NativeBrowserAuthority.Failure.staleRun }
            refreshSettledBrowserDocument()
            return permit
        }
        guard Self.permitsFixtureNavigation(to: url) else { throw NativeBrowserAuthority.Failure.unavailable }
        try await browserDOM.validateRevision(expectedURL: ticket.url)
        try beginBrowserAgentTransferSource(for: ticket, requestedURL: url)
        navigationIssue = nil
        addressInput = url.absoluteString
        isBrowserDocumentAvailable = false
        invalidateDownloadConversionOwnership()
        invalidateBrowserDocument(to: url)
        issuedNavigation = webView.load(URLRequest(url: url))
        currentNavigation = issuedNavigation
        guard issuedNavigation != nil else { throw NativeBrowserAuthority.Failure.unavailable }
        return permit
    }

    // MARK: - Policy Decision Seams

    func decidePolicyFor(action requestURL: URL?, isMainFrame: Bool, isDownload: Bool, hasTargetFrame: Bool) -> (policy: WKNavigationActionPolicy, issue: String?) {
        if isDownload {
            guard let requestURL, case .success = LocalPreviewURLPolicy.validate(requestURL) else {
                return (.cancel, "This download address is not permitted.")
            }
            return (.download, nil)
        }
        if !hasTargetFrame {
            guard let requestURL, case .success = LocalPreviewURLPolicy.validate(requestURL) else {
                return (.cancel, "This new tab address is not permitted.")
            }
            return (.allow, nil)
        }
        guard let requestURL else {
            return (.cancel, nil)
        }
        if isMainFrame {
            switch LocalPreviewURLPolicy.validate(requestURL) {
            case .success:
                return (.allow, nil)
            case .failure(let violation):
                return (.cancel, violation.localizedDescription)
            }
        }
        guard let scheme = requestURL.scheme?.lowercased(),
              LocalPreviewURLPolicy.allowedSchemes.contains(scheme) else {
            return (.cancel, nil)
        }
        if requestURL.user != nil || requestURL.password != nil {
            return (.cancel, nil)
        }
        return (.allow, nil)
    }

    func decidePolicyFor(response url: URL?, isMainFrame: Bool, canShowMIMEType: Bool, contentDisposition: String?) -> (policy: WKNavigationResponsePolicy, issue: String?) {
        guard let url else {
            return (.cancel, "Response URL is missing.")
        }
        guard let scheme = url.scheme?.lowercased(),
              LocalPreviewURLPolicy.allowedSchemes.contains(scheme) else {
            return (.cancel, "Scheme '\(url.scheme ?? "none")' is not permitted in this browser.")
        }
        if url.user != nil || url.password != nil {
            return (.cancel, "URLs containing credentials (user:password@) are not permitted.")
        }
        if isMainFrame {
            switch LocalPreviewURLPolicy.validate(url) {
            case .success:
                break
            case .failure(let violation):
                return (.cancel, "Response redirected to an unsupported address: \(violation.localizedDescription)")
            }
        }
        if contentDisposition?.lowercased().contains("attachment") == true || !canShowMIMEType {
            return (.download, nil)
        }
        return (.allow, nil)
    }

    func handleJavaScriptAlert(message: String, frame: WKFrameInfo? = nil,
                               completionHandler: @escaping () -> Void) {
        guard !isTornDown else {
            completionHandler()
            return
        }
        presentPageDialog(kind: "alert", message: message, frame: frame) { _, _ in completionHandler() }
    }

    func handleJavaScriptConfirm(message: String, frame: WKFrameInfo? = nil,
                                 completionHandler: @escaping (Bool) -> Void) {
        guard !isTornDown else {
            completionHandler(false)
            return
        }
        presentPageDialog(kind: "confirm", message: message, frame: frame) { approved, _ in completionHandler(approved) }
    }

    func handleJavaScriptPrompt(prompt: String, frame: WKFrameInfo? = nil,
                                completionHandler: @escaping (String?) -> Void) {
        guard !isTornDown else {
            completionHandler(nil)
            return
        }
        presentPageDialog(kind: "prompt", message: prompt, frame: frame) { approved, value in
            completionHandler(approved ? value : nil)
        }
    }

    func handleMediaCapturePermission(decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        guard !isTornDown else {
            decisionHandler(.deny)
            return
        }
        navigationIssue = "Camera and microphone capture are disabled in this browser."
        decisionHandler(.deny)
    }

    func handleOpenPanel(completionHandler: @escaping ([URL]?) -> Void) {
        guard !isTornDown else {
            completionHandler(nil)
            return
        }
        navigationIssue = "File selection requires a visible browser page and your choice."
        completionHandler(nil)
    }

    private func handleOpenPanel(parameters: WKOpenPanelParameters, frame: WKFrameInfo,
                                 completionHandler: @escaping ([URL]?) -> Void) {
        guard !isTornDown, pendingUploadPanels.isEmpty, let window = webView.window,
              let pageURL = webView.url, let documentID = browserAuthority.documentID,
              frame.request.url.flatMap(NativeBrowserAuthority.origin) == NativeBrowserAuthority.origin(of: pageURL) else {
            completionHandler(nil); return
        }
        let agent: BrowserAgentTransferSource?
        if browserAuthority.run != nil || hasUnattributedRecentAgentTransfer {
            guard frame.isMainFrame, isBrowserAgentVisible(),
                  let source = agentTransferSource, agentUpload?.requestID == source.requestID,
                  agentUpload?.opened == false, browserAuthority.pending?.kind == .upload,
                  browserAuthority.pending?.id == source.requestID,
                  documentID == source.documentID, pageURL == source.pageURL,
                  canContinueBrowserAgentTransfer(source) else {
                completionHandler(nil); return
            }
            agentUpload?.opened = true
            agent = source
        } else {
            agent = nil
        }
        let panel = NSOpenPanel()
        let allowsDirectories = agent == nil && parameters.allowsDirectories
        panel.canChooseFiles = true
        panel.canChooseDirectories = allowsDirectories
        panel.allowsMultipleSelection = agent == nil && parameters.allowsMultipleSelection
        panel.message = "Choose files to upload to \(NativeBrowserAuthority.origin(of: pageURL) ?? "this page")"
        if agent?.run.grant.tabScoped == true { panel.prompt = "Choose for Upload" }
        let id = UUID(), epoch = browserTransferReviewEpoch
        pendingUploadPanels[id] = (panel, completionHandler)
        if let agent { pendingAgentUploads[id] = agent.requestID }
        presentUploadPicker(panel, window) { [weak self] response in
            guard let self, self.pendingUploadPanels[id] != nil else { return }
            guard response == .OK, !self.isTornDown, self.browserTransferReviewEpoch == epoch,
                  self.browserAuthority.documentID == documentID, self.webView.url == pageURL else {
                self.completeUploadPanel(id, urls: nil); return
            }
            let chosen = self.chosenUploadURLs(panel)
            Task { @MainActor [weak self] in
                guard let self else { return }
                let safe = await Task.detached {
                    !chosen.isEmpty && chosen.count <= (agent == nil ? 16 : 1) &&
                        chosen.allSatisfy { Self.isSafeChosenUpload($0, allowsDirectories: allowsDirectories) }
                }.value
                guard self.pendingUploadPanels[id] != nil else { return }
                guard safe, !self.isTornDown, self.browserTransferReviewEpoch == epoch,
                      self.browserAuthority.documentID == documentID, self.webView.url == pageURL else {
                    self.completeUploadPanel(id, urls: nil); return
                }
                guard let agent else {
                    guard self.browserAuthority.run == nil, !self.hasUnattributedRecentAgentTransfer else {
                        self.completeUploadPanel(id, urls: nil); return
                    }
                    self.completeUploadPanel(id, urls: chosen)
                    return
                }
                let file = chosen[0]
                let request = BrowserTransferRequest(kind: .upload, sourceURL: pageURL,
                    suggestedFilename: file.lastPathComponent, sessionID: self.browserAuthority.sessionID,
                    documentID: agent.documentID, runID: agent.run.id,
                    agentRequestID: agent.requestID, expiresAt: agent.expiresAt)
                self.registerBrowserTransfer(request, source: agent)
                defer { self.finishBrowserTransfer(request) }
                guard self.canApproveBrowserTransfer(request) else {
                    self.completeUploadPanel(id, urls: nil); return
                }
                // In a chat-owned tab the picker names the receiving site and
                // the person selects the only file this action may expose.
                let approved = agent.run.grant.tabScoped ? true : await self.requestBrowserTransferReview(request)
                guard approved, self.canApproveBrowserTransfer(request),
                      self.pendingUploadPanels[id] != nil, self.isBrowserAgentVisible(),
                      self.agentUpload?.requestID == agent.requestID,
                      self.browserAuthority.pending?.id == agent.requestID,
                      self.browserAuthority.documentID == documentID, self.webView.url == pageURL,
                      !self.webView.isLoading else {
                    self.completeUploadPanel(id, urls: nil); return
                }
                self.completeUploadPanel(id, urls: [file])
            }
        }
    }

    private func completeUploadPanel(_ id: UUID, urls: [URL]?) {
        guard let (_, complete) = pendingUploadPanels.removeValue(forKey: id) else { return }
        if let requestID = pendingAgentUploads.removeValue(forKey: id),
           agentUpload?.requestID == requestID {
            agentUpload?.approved = urls?.count == 1
        }
        complete(urls)
    }

    private nonisolated static func isSafeChosenUpload(_ url: URL, allowsDirectories: Bool) -> Bool {
        guard url.isFileURL, url.query == nil, url.fragment == nil else { return false }
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT != S_IFLNK else { return false }
        return info.st_mode & S_IFMT == S_IFREG || (allowsDirectories && info.st_mode & S_IFMT == S_IFDIR)
    }

    func handleAuthChallenge(method: String, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard !isTornDown else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        if method == (NSURLAuthenticationMethodServerTrust as String) {
            completionHandler(.performDefaultHandling, nil)
        } else {
            navigationIssue = "HTTP authentication challenges are not supported in this browser."
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }

    /// WebKit reports a policy cancellation again as a navigation error. Keep the
    /// actionable refusal instead of replacing it with "Frame load interrupted".
    func recordPolicyIssue(_ issue: String) {
        hasPendingPolicyCancellation = true
        navigationIssue = issue
    }

    private func shouldPreservePolicyIssue(for error: NSError) -> Bool {
        // WebKitErrors.h: WebKitErrorFrameLoadInterruptedByPolicyChange = 102.
        // This legacy domain is still emitted by WKWebView for response denial.
        let isPolicyCancellation = error.domain == "WebKitErrorDomain" && error.code == 102
        guard hasPendingPolicyCancellation else { return false }
        hasPendingPolicyCancellation = false
        return isPolicyCancellation
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard !isTornDown else {
            decisionHandler(.cancel)
            return
        }
        // loadHTMLString's synthetic base URL also produces an .other action.
        if navigationAction.navigationType != .other,
           !Self.permitsFixtureNavigation(to: navigationAction.request.url) {
            decisionHandler(.cancel)
            return
        }
        if let url = navigationAction.request.url {
            recordHumanNavigation(to: url, navigationType: navigationAction.navigationType,
                isMainFrame: navigationAction.sourceFrame.isMainFrame && navigationAction.targetFrame?.isMainFrame != false)
        }
        if let url = navigationAction.request.url, navigationRequiresLocalConsent(url) {
            guard case .success = LocalPreviewURLPolicy.validate(url), let consent = agentNavigationConsent,
                  navigationAction.targetFrame?.isMainFrame == true else {
                decisionHandler(.cancel)
                return
            }
            let epoch = navigationEpoch
            let userHadControl = browserAuthority.isUserInControl
            Task { @MainActor [weak self] in
                guard let self, await consent.authorize(url, userAddress: self.userNavigatedAddress),
                      !self.isTornDown, self.agentNavigationConsent === consent, self.navigationEpoch == epoch,
                      self.browserAuthority.isUserInControl == userHadControl else {
                    decisionHandler(.cancel)
                    return
                }
                self.finishNavigationPolicy(for: navigationAction, decisionHandler: decisionHandler)
            }
            return
        }
        finishNavigationPolicy(for: navigationAction, decisionHandler: decisionHandler)
    }

    func navigationRequiresLocalConsent(_ url: URL) -> Bool {
        guard isAgentOwned || agentNavigationConsent != nil && browserAuthority.run != nil,
              NativeBrowserPrivateNetwork.isPrivate(url) else { return false }
        if let userNavigatedAddress, let host = NativeBrowserPrivateNetwork.canonicalHost(of: url),
           host == NativeBrowserPrivateNetwork.canonicalHost(of: userNavigatedAddress) { return false }
        return agentNavigationConsent?.allowsNavigation(to: url, userAddress: userNavigatedAddress) != true
    }

    func authorizeCurrentAgentPage() async -> Bool {
        guard let url = webView.url, navigationRequiresLocalConsent(url) else { return true }
        guard let consent = agentNavigationConsent,
              await consent.authorize(url, userAddress: userNavigatedAddress),
              webView.url == url, agentNavigationConsent === consent, !isTornDown else { return false }
        return true
    }

    private func finishNavigationPolicy(for navigationAction: WKNavigationAction,
                                        decisionHandler: (WKNavigationActionPolicy) -> Void) {
        guard !isTornDown else { decisionHandler(.cancel); return }
        let agentSource = navigationAction.sourceFrame.isMainFrame && navigationAction.targetFrame?.isMainFrame == true
            ? agentSourceForNavigation(to: navigationAction.request.url) : nil
        let (policy, issue) = decidePolicyFor(
            action: navigationAction.request.url,
            isMainFrame: navigationAction.targetFrame?.isMainFrame == true,
            isDownload: navigationAction.shouldPerformDownload,
            hasTargetFrame: navigationAction.targetFrame != nil
        )
        if let issue {
            recordPolicyIssue(issue)
        }
        if policy == .allow, navigationAction.targetFrame?.isMainFrame == true {
            invalidateDownloadConversionOwnership()
            agentNavigationSource = agentSource
            // Same-document fragment transitions do not always start WKNavigation.
            let target = navigationAction.request.url
            if let history = pendingHistoryTraversal,
               navigationAction.navigationType != .backForward || target != history.target {
                pendingHistoryTraversal = nil
            }
            // A redirect receives another action-policy callback on the existing
            // provisional navigation, but no second didStart callback. Retain the
            // exact candidate URL; only its matching redirect callback may settle
            // this start fence. A new issued navigation or user link is excluded.
            pendingRedirectURL = navigationAction.navigationType == .other
                && currentNavigation != nil && issuedNavigation == nil && webView.isLoading
                ? target : nil
            let fragmentOnly = target != nil
                && navigationAction.navigationType != .reload
                && navigationAction.navigationType != .formSubmitted
                && navigationAction.navigationType != .formResubmitted
                && target != webView.url && target?.fragment != webView.url?.fragment
                && target?.removingFragment == webView.url?.removingFragment
                && (navigationAction.request.httpMethod ?? "GET") == "GET"
            awaitingNavigationStart = !fragmentOnly
            if !fragmentOnly { isBrowserDocumentAvailable = false }
            invalidateBrowserDocument(to: navigationAction.request.url)
        }
        if policy == .download {
            admitDownloadConversion(source: navigationAction,
                isMainFrame: navigationAction.targetFrame?.isMainFrame == true, agent: agentSource)
        }
        decisionHandler(policy)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        guard !isTornDown else {
            decisionHandler(.cancel)
            return
        }
        if let url = navigationResponse.response.url, navigationRequiresLocalConsent(url) {
            decisionHandler(.cancel)
            return
        }
        let http = navigationResponse.response as? HTTPURLResponse
        let disposition = http?.value(forHTTPHeaderField: "Content-Disposition")
        let (policy, issue) = decidePolicyFor(
            response: navigationResponse.response.url,
            isMainFrame: navigationResponse.isForMainFrame,
            canShowMIMEType: navigationResponse.canShowMIMEType,
            contentDisposition: disposition
        )
        if let issue {
            recordPolicyIssue(issue)
        }
        if policy == .allow, navigationResponse.isForMainFrame,
           let url = navigationResponse.response.url,
           let grant = browserAuthority.grant,
           !grant.allows(url) {
            stopBrowserAgentAccess()
        }
        if policy == .download {
            admitDownloadConversion(source: navigationResponse, isMainFrame: navigationResponse.isForMainFrame,
                agent: navigationResponse.isForMainFrame ? agentNavigationSource : nil)
        }
        decisionHandler(policy)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        guard webView === self.webView, let url = navigationAction.request.url else {
            download.cancel(nil); return
        }
        guard consumeDownloadConversion(source: navigationAction) else { download.cancel(nil); return }
        attachDownload(download, sourceURL: url, agent: downloadConversion?.agent,
            explicitHuman: consumeHumanDownloadInput(download))
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        guard webView === self.webView, let url = navigationResponse.response.url else {
            download.cancel(nil); return
        }
        guard consumeDownloadConversion(source: navigationResponse) else { download.cancel(nil); return }
        attachDownload(download, sourceURL: url, agent: downloadConversion?.agent,
            explicitHuman: consumeHumanDownloadInput(download))
    }

    private func invalidateDownloadConversionOwnership() {
        navigationEpoch = UUID()
        downloadConversion = nil
        agentNavigationSource = nil
    }

    private func admitDownloadConversion(source: AnyObject, isMainFrame: Bool, agent: BrowserAgentTransferSource?) {
        downloadConversion = DownloadConversionAdmission(source: source, agent: agent,
            humanInputID: hasExplicitBrowserControl ? browserHumanInputID : nil, navigationEpoch: navigationEpoch,
            renderedURL: lastCommittedPageURL, isMainFrame: isMainFrame)
    }

    private func consumeDownloadConversion(source: AnyObject) -> Bool {
        guard !isTornDown, let admission = downloadConversion,
              admission.source === source, admission.navigationEpoch == navigationEpoch,
              !admission.converted else { return false }
        downloadConversion?.converted = true
        settleDownloadConversionIfReady()
        return true
    }

    @discardableResult private func settleDownloadConversionIfReady() -> Bool {
        guard !isTornDown, let admission = downloadConversion,
              admission.converted, admission.navigationEpoch == navigationEpoch,
              admission.isMainFrame, let renderedURL = admission.renderedURL,
              renderedURL == lastCommittedPageURL, webView.url == renderedURL,
              webView.backForwardList.currentItem?.url == renderedURL,
              !webView.isLoading else { return false }
        if admission.settled { return true }
        // This exact policy admission still owns the navigation epoch. URL
        // equality alone cannot distinguish a newer same-URL reload/navigation.
        downloadConversion?.settled = true
        agentNavigationSource = nil
        currentNavigation = nil
        issuedNavigation = nil
        pendingRedirectURL = nil
        awaitingNavigationStart = false
        isLoading = false
        isBrowserDocumentAvailable = true
        addressInput = renderedURL.absoluteString
        if browserAuthority.documentURL != renderedURL || browserAuthority.documentID == nil {
            browserAuthority.documentSettled(at: renderedURL)
        }
        return true
    }

    private func consumeHumanDownloadInput(_ download: WKDownload) -> Bool {
        guard #available(macOS 15.2, *), let admission = downloadConversion,
              admission.agent == nil, let inputID = admission.humanInputID,
              inputID == browserHumanInputID, hasExplicitBrowserControl,
              download.webView === webView, download.isUserInitiated,
              download.originatingFrame.isMainFrame else { return false }
        browserHumanInputID = nil
        return true
    }

    private func attachDownload(_ download: WKDownload, sourceURL: URL, agent: BrowserAgentTransferSource?, explicitHuman: Bool) {
        if browserDownloads == nil { browserDownloads = BrowserDownloadCoordinator(session: self) }
        browserDownloads?.attach(download, sourceURL: sourceURL, agent: agent, explicitHuman: explicitHuman)
    }

    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        handleAuthChallenge(method: challenge.protectionSpace.authenticationMethod, completionHandler: completionHandler)
    }

    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        guard !isTornDown, webView === self.webView, let navigation,
              navigation === currentNavigation, issuedNavigation == nil,
              let target = pendingRedirectURL, target == webView.url else { return }
        pendingRedirectURL = nil
        awaitingNavigationStart = false
        invalidateBrowserDocument(to: target)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard !isTornDown, webView === self.webView, let navigation else { return }
        if let issuedNavigation, navigation !== issuedNavigation { return }
        guard awaitingNavigationStart || navigation === issuedNavigation else { return }
        issuedNavigation = nil
        pendingRedirectURL = nil
        awaitingNavigationStart = false
        currentNavigation = navigation
        isBrowserDocumentAvailable = false
        invalidateBrowserDocument(to: webView.url)
        recordNavigationStart()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !isTornDown, webView === self.webView, let navigation, navigation === currentNavigation else { return }
        guard !awaitingNavigationStart, !webView.isLoading else { return }
        currentNavigation = nil
        invalidateDownloadConversionOwnership()
        issuedNavigation = nil
        isLoading = false
        isBrowserDocumentAvailable = true
        if let url = webView.url, url.absoluteString != "about:blank" {
            currentURL = url
            lastCommittedPageURL = url
            addressInput = url.absoluteString
            browserAuthority.documentSettled(at: url)
            #if FUSION_QA_PROFILE && !FUSION_VISUAL_QA_PROFILE && !FUSION_CHATGPT_CATALOG_QA
            NativeBrowserRendererPIDDiagnostic.record(session: self)
            #endif
            if let recoveringPageURL {
                let reloaded = recoveringPageURL == url
                settleRendererRecovery(reloaded ? .rendererReloaded : .rendererRecoveryStopped)
                navigationIssue = reloaded ? "The page stopped unexpectedly and was reloaded."
                    : "The page stopped. Reload manually to continue."
            }
            if wakeCheckURL == url { navigationIssue = nil; wakeCheckURL = nil }
        }
        if isFindPresented && !findQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            executeFind(findQuery, backwards: false)
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard !isTornDown, webView === self.webView, let navigation, navigation === currentNavigation else { return }
        guard !awaitingNavigationStart else { return }
        currentNavigation = nil
        settleRendererRecovery(.rendererRecoveryStopped)
        issuedNavigation = nil
        isBrowserDocumentAvailable = false
        isLoading = false
        invalidateFindAfterNavigationFailure()
        let nsError = error as NSError
        if shouldPreservePolicyIssue(for: nsError) { return }
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return
        }
        navigationIssue = "Page load failed: \(error.localizedDescription)"
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard !isTornDown, webView === self.webView, let navigation, navigation === currentNavigation else { return }
        guard !awaitingNavigationStart else { return }
        currentNavigation = nil
        settleRendererRecovery(.rendererRecoveryStopped)
        issuedNavigation = nil
        isBrowserDocumentAvailable = false
        recordProvisionalFailure(error)
    }

    func recordNavigationStart() {
        guard !isTornDown else { return }
        isLoading = true
        hasPendingPolicyCancellation = false
        if recoveringPageURL == nil { navigationIssue = nil }
    }

    func recordProvisionalFailure(_ error: Error) {
        guard !isTornDown else { return }
        isLoading = false
        invalidateFindAfterNavigationFailure()
        let nsError = error as NSError
        if shouldPreservePolicyIssue(for: nsError) { return }
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return
        }
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCannotConnectToHost,
           let host = URL(string: addressInput)?.host?.lowercased(),
           LocalPreviewURLPolicy.allowedHosts.contains(host) {
            navigationIssue = "Could not connect to local server. Make sure your local app is running and port is correct."
        } else {
            navigationIssue = "Could not load address: \(error.localizedDescription)"
        }
    }

    // MARK: - WKUIDelegate

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard !isTornDown, webView === self.webView else { return }
        let recoveryURL = webView.url == lastCommittedPageURL ? lastCommittedPageURL : nil
        let crashedRun = browserAuthority.run
        browserAuthority.invalidateEffects()
        isBrowserDocumentAvailable = false
        invalidateBrowserDocument(to: webView.url)
        clearFindHighlights()
        invalidateDownloadConversionOwnership()
        currentNavigation = nil
        issuedNavigation = nil
        awaitingNavigationStart = false
        isLoading = false
        recoveringPageURL = nil
        let mayReload = recoveryURL.map { url in
            if case .success = LocalPreviewURLPolicy.validate(url) {
                return crashRecoveryAttempts.insert(url).inserted
            }
            return false
        } ?? false
        if let crashedRun, let observer = rendererTerminationObserver, observer.0 == crashedRun {
            observer.1(UUID(), mayReload)
        }
        if let crashedRun, browserAuthority.run == crashedRun {
            rendererRecoveryReport = (crashedRun, mayReload ? .rendererReloading : .rendererRecoveryStopped)
        }
        guard let recoveryURL, mayReload else {
            navigationIssue = "The browser page stopped. Reload manually to continue."
            return
        }
        navigationIssue = "The browser page stopped. Trying one safe reload."
        recoveringPageURL = recoveryURL
        issuedNavigation = performAgentReload(recoveryURL)
        currentNavigation = issuedNavigation
        if issuedNavigation == nil {
            settleRendererRecovery(.rendererRecoveryStopped)
            navigationIssue = "The browser page stopped. Automatic reload failed; reload manually."
        }
    }

    func browserDidWake() {
        guard !isTornDown else { return }
        let url = webView.url
        let wasSettled = browserAuthority.documentURL == url && browserAuthority.documentID != nil
        browserAuthority.invalidateEffects()
        revokeAgentTransferSource()
        isBrowserDocumentAvailable = false
        invalidateBrowserDocument(to: url)
        let epoch = wakeEpoch
        guard wasSettled, let url, !webView.isLoading,
              !awaitingNavigationStart, issuedNavigation == nil, currentNavigation == nil else { return }
        wakeCheckURL = url
        navigationIssue = "Checking browser page after wake."
        performWakeReadyCheck { [weak self] ready in
            guard let self, !self.isTornDown, self.wakeEpoch == epoch,
                  self.webView.url == url, !self.webView.isLoading,
                  !self.awaitingNavigationStart, self.issuedNavigation == nil,
                  self.currentNavigation == nil,
                  self.browserAuthority.documentID == nil else { return }
            guard ready else {
                self.wakeEpoch = UUID()
                self.navigationIssue = "The browser page did not resume after wake. Reload to continue."
                return
            }
            self.browserAuthority.documentSettled(at: url)
            self.isBrowserDocumentAvailable = true
            self.wakeCheckURL = nil
            self.navigationIssue = nil
        }
        let timeout = wakeReadyTimeout
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: timeout)
            guard let self, !self.isTornDown, self.wakeEpoch == epoch,
                  self.browserAuthority.documentID == nil else { return }
            self.wakeEpoch = UUID()
            self.navigationIssue = "The browser page did not resume after wake. Reload to continue."
        }
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard !isTornDown, webView === self.webView,
              let destination = navigationAction.request.url,
              case .success = LocalPreviewURLPolicy.validate(destination),
              !navigationRequiresLocalConsent(destination),
              let sourceURL = webView.url,
              let origin = Self.browserSecurityOrigin(navigationAction.sourceFrame.securityOrigin),
              browserAuthority.documentID != nil,
              let window = webView.window, onOpenNewTab != nil else {
            navigationIssue = "This page could not open a new browser tab."
            return nil
        }
        let needsHumanControl = browserAuthority.run != nil && !browserAuthority.isUserInControl
        if needsHumanControl { noteBrowserNeedsUser() }
        guard let documentID = browserAuthority.documentID else { return nil }
        let saved = permission(for: origin, kind: .popUps)
        if saved == .deny { return nil }
        if saved == .allow && mayReuseSavedSiteAllow {
            onOpenNewTab?(destination)
            return nil
        }
        let alert = NSAlert()
        alert.messageText = "Open new browser tab?"
        alert.informativeText = "\(origin) wants to open \(destination.absoluteString). \(permissionDuration)"
        BrowserDecisionAlert.configure(alert, allow: "Open Tab", deny: "Cancel")
        BrowserDecisionAlert.beginSheet(alert, for: window) { [weak self] response in
            guard let self, !self.isTornDown, self.webView.url == sourceURL,
                  self.browserAuthority.documentID == documentID else { return }
            if self.browserAuthority.run != nil { self.takeOverBrowser() }
            let allowed = response == .alertFirstButtonReturn
            self.rememberPermission(allowed ? .allow : .deny, for: origin, kind: .popUps)
            if allowed { self.onOpenNewTab?(destination) }
        }
        return nil
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        guard webView === self.webView else { completionHandler(); return }
        handleJavaScriptAlert(message: message, frame: frame, completionHandler: completionHandler)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        guard webView === self.webView else { completionHandler(false); return }
        handleJavaScriptConfirm(message: message, frame: frame, completionHandler: completionHandler)
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        guard webView === self.webView else { completionHandler(nil); return }
        handleJavaScriptPrompt(prompt: prompt, frame: frame, completionHandler: completionHandler)
    }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType, decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        guard webView === self.webView else { decisionHandler(.deny); return }
        let kinds: [BrowserPermissionKind]
        switch type {
        case .camera: kinds = [.camera]
        case .microphone: kinds = [.microphone]
        case .cameraAndMicrophone: kinds = [.camera, .microphone]
        @unknown default: decisionHandler(.deny); return
        }
        promptPagePermission(kinds, origin: origin, frame: frame, complete: decisionHandler)
    }

    @available(macOS 27.0, *)
    func webView(_ webView: WKWebView, requestGeolocationPermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        guard webView === self.webView else { decisionHandler(.deny); return }
        promptPagePermission([.location], origin: origin, frame: frame) { [weak self] decision in
            guard let self, decision == .grant else { decisionHandler(.deny); return }
            decisionHandler(self.systemLocationFailure() == nil ? .grant : .deny)
        }
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        guard webView === self.webView else { completionHandler(nil); return }
        handleOpenPanel(parameters: parameters, frame: frame, completionHandler: completionHandler)
    }

    func webViewDidClose(_ webView: WKWebView) {
        guard !isTornDown else { return }
        guard webView === self.webView else { return }
        isBrowserDocumentAvailable = false
        stopBrowserAgentAccess()
        invalidateBrowserDocument(to: nil)
        invalidateDownloadConversionOwnership()
        currentNavigation = nil
        issuedNavigation = nil
        awaitingNavigationStart = false
        isLoading = false
        navigationIssue = "Window close requested by page script."
    }
}

private extension URL {
    var removingFragment: URL? {
        guard var components = URLComponents(url: self, resolvingAgainstBaseURL: false) else { return nil }
        components.fragment = nil
        return components.url
    }
}
