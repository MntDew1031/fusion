import AppKit
import Foundation
import WebKit

@MainActor
final class BrowserDownloadCoordinator: NSObject, WKDownloadDelegate {
    private static let stagingLimit: Int64 = 2_000_000_000
    private static var reservedStagingBytes: Int64 = 0
    private static var activeStagePaths: Set<String> = []

    private final class Cancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var active = true
        func cancel() { lock.withLock { active = false } }
        func permitsWork() -> Bool { lock.withLock { active } }
    }

    private final class Entry {
        let id = UUID()
        let download: WKDownload
        let agent: LocalPreviewSession.BrowserAgentTransferSource?
        let reviewEpoch: Int
        var suggestedFilename = "download"
        var stage: URL?
        var stageIdentity: BrowserDownloadFinalizer.Identity?
        var reservedBytes: Int64 = 0
        var expectedBytes: Int64 = 0
        var progress: NSKeyValueObservation?
        var transferFinished = false
        var needsSave = false
        var finalizing = false
        var destinationDecision: ((URL?) -> Void)?
        var savePanel: NSSavePanel?
        var replacementAlert: NSAlert?
        var expiration: Task<Void, Never>?
        let cancellation = Cancellation()
        init(download: WKDownload, agent: LocalPreviewSession.BrowserAgentTransferSource?, reviewEpoch: Int) {
            self.download = download; self.agent = agent; self.reviewEpoch = reviewEpoch
        }
    }

    private weak var session: LocalPreviewSession?
    private var entries: [ObjectIdentifier: Entry] = [:]

    init(session: LocalPreviewSession) { self.session = session }

    func attach(_ download: WKDownload, sourceURL: URL, agent: LocalPreviewSession.BrowserAgentTransferSource?, explicitHuman: Bool) {
        guard let session, !session.isTornDown,
              case .success = LocalPreviewURLPolicy.validate(sourceURL) else {
            download.cancel(nil); return
        }
        if agent == nil && !explicitHuman && session.hasUnattributedRecentAgentTransfer {
            session.noteBrowserNeedsUser()
            download.cancel(nil)
            return
        }
        if session.browserAuthority.run != nil && agent == nil && !explicitHuman {
            session.noteBrowserNeedsUser()
            download.cancel(nil)
            return
        }
        if let agent {
            guard agent.permit.authorize(), session.browserAuthority.run == agent.run,
                  session.canContinueBrowserAgentTransfer(agent),
                  agent.requestedURL == nil || agent.requestedURL == download.originalRequest?.url else {
                session.noteBrowserNeedsUser()
                download.cancel(nil)
                return
            }
        }
        entries[ObjectIdentifier(download)] = Entry(download: download, agent: agent,
            reviewEpoch: session.browserTransferReviewEpoch)
        if let entry = entries[ObjectIdentifier(download)] {
            session.recordDownload(entry.id, filename: Self.safeName(sourceURL.lastPathComponent), status: "Starting")
            if let agent {
                let id = entry.id
                let remaining = max(0, agent.expiresAt.timeIntervalSince(session.browserTransferNow()))
                entry.expiration = Task { @MainActor [weak self, weak session] in
                    do { try await Task.sleep(for: .seconds(remaining)) } catch { return }
                    guard let self, let expired = self.entries.values.first(where: { $0.id == id }) else { return }
                    self.cancelDownload(id)
                    session?.recordDownload(id, filename: expired.suggestedFilename, status: "Expired")
                    session?.downloadNotice = "The agent transfer expired. Ask again to start a new request."
                }
            }
        }
        download.delegate = self
    }

    func hasTransfer(for requestID: UUID) -> Bool {
        entries.values.contains { $0.agent?.requestID == requestID && !$0.needsSave }
    }

    func cancelAll() {
        for key in Array(entries.keys) { stopDownload(for: key) }
    }

    func cancelAgentTransfers() {
        for (key, entry) in entries where entry.agent != nil { stopDownload(for: key) }
    }

    func cancelDownload(_ id: UUID) {
        guard let key = entries.first(where: { $0.value.id == id })?.key else { return }
        stopDownload(for: key)
    }

    private func stopDownload(for key: ObjectIdentifier, status: String = "Cancelled") {
        guard let entry = removeEntry(forKey: key) else { return }
        entry.cancellation.cancel()
        dismissPrompts(for: entry)
        session?.recordDownload(entry.id, filename: entry.suggestedFilename, status: status)
        let complete = entry.destinationDecision
        entry.destinationDecision = nil
        complete?(nil)
        if entry.transferFinished {
            if !entry.finalizing { discardStage(for: entry) }
        } else if entry.stage == nil {
            entry.download.cancel(nil)
            discardStage(for: entry)
        } else {
            entry.download.cancel { [self] _ in discardStage(for: entry) }
        }
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
        let key = ObjectIdentifier(download)
        let entry = entries[key]
        guard let session, let entry, !session.isTornDown,
              let finalSource = response.url,
              case .success = LocalPreviewURLPolicy.validate(finalSource) else {
            if let entry { session?.recordDownload(entry.id, filename: entry.suggestedFilename, status: "Blocked") }
            completionHandler(nil); removeEntry(forKey: key); return
        }
        entry.destinationDecision = completionHandler
        let name = Self.safeName(suggestedFilename)
        entry.suggestedFilename = name
        guard response.expectedContentLength <= Self.stagingLimit else {
            blockOversizedDownload(for: key)
            return
        }
        // WebKit writes before reporting progress. Only accept a fixed, unencoded HTTP body.
        guard let http = response as? HTTPURLResponse,
              http.value(forHTTPHeaderField: "Transfer-Encoding") == nil,
              (http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased() ?? "identity") == "identity",
              let length = http.value(forHTTPHeaderField: "Content-Length"),
              !length.isEmpty, length.utf8.allSatisfy({ (48...57).contains($0) }),
              let expected = Int64(length), expected == response.expectedContentLength else {
            session.downloadNotice = "Fusion needs a known, uncompressed download size before saving."
            stopDownload(for: key, status: "Blocked: Download size is unknown")
            return
        }
        // A minimum reservation also bounds disk overhead and the number of tiny staged files.
        let reservation = max(expected, 1024 * 1024)
        guard reservation <= Self.stagingLimit - Self.reservedStagingBytes else {
            blockFullStaging(for: key)
            return
        }
        Self.reservedStagingBytes += reservation
        entry.reservedBytes = reservation
        entry.expectedBytes = expected
        session.recordDownload(entry.id, filename: name, status: "Waiting for Downloads access")
        let opener = session.browserDownloadPrepareStage
        let directory = session.browserDownloadDirectoryOverride
        let activePaths = Self.activeStagePaths
        let limit = Self.stagingLimit
        Task { @MainActor [weak self, weak session] in
            // TCC and disk waits must not hold WebKit's destination callback or the UI actor.
            let prepared = await Task.detached(priority: .userInitiated) {
                Result {
                    let stage = try opener(directory)
                    let retainedBytes = try BrowserDownloadFinalizer.retainedStagingBytes(
                        in: stage.deletingLastPathComponent(), excluding: activePaths, limit: limit)
                    return (stage, retainedBytes)
                }
            }.value
            guard let self, let session, self.entries[key] === entry else { return }
            guard case .success(let (stage, retainedBytes)) = prepared else {
                session.recordDownload(entry.id, filename: name, status: "Blocked: Fusion can't write to Downloads")
                session.downloadNotice = "Allow Downloads access in System Settings, Privacy & Security, Files and Folders, then try again."
                self.resolveDestination(for: key, entry: entry, url: nil)
                return
            }
            guard retainedBytes <= limit - Self.reservedStagingBytes else {
                self.blockFullStaging(for: key)
                return
            }
            guard !session.isTornDown, self.isAgentTransferValid(entry, session: session) else {
                session.recordDownload(entry.id, filename: name, status: "Cancelled")
                self.resolveDestination(for: key, entry: entry, url: nil); return
            }
            if let agent = entry.agent {
                session.recordDownload(entry.id, filename: name, status: "Waiting for approval")
                let request = BrowserTransferRequest(kind: .download, sourceURL: finalSource,
                    suggestedFilename: name, sessionID: session.browserAuthority.sessionID,
                    documentID: agent.documentID, runID: agent.run.id,
                    agentRequestID: agent.requestID, expiresAt: agent.expiresAt)
                session.registerBrowserTransfer(request, source: agent)
                guard session.canApproveBrowserTransfer(request),
                      await session.requestBrowserTransferReview(request),
                      session.canApproveBrowserTransfer(request) else {
                    session.finishBrowserTransfer(request)
                    guard self.entries[key] === entry else { return }
                    session.recordDownload(entry.id, filename: name,
                        status: session.browserTransferNow() >= agent.expiresAt ? "Expired" : "Blocked")
                    self.resolveDestination(for: key, entry: entry, url: nil)
                    return
                }
                session.finishBrowserTransfer(request)
                session.recordDownload(entry.id, filename: name, status: "Downloading")
            }
            guard !session.isTornDown, self.entries[key] === entry,
                  self.isAgentTransferValid(entry, session: session) else {
                session.recordDownload(entry.id, filename: name, status: "Cancelled")
                self.resolveDestination(for: key, entry: entry, url: nil); return
            }
            entry.stage = stage
            Self.activeStagePaths.insert(stage.path)
            let id = entry.id
            entry.progress = download.progress.observe(\.completedUnitCount, options: [.new]) { [weak self] _, change in
                guard let bytes = change.newValue, bytes > expected else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.entries[key]?.id == id else { return }
                    self.blockOversizedDownload(for: key)
                }
            }
            session.recordDownload(entry.id, filename: name, status: "Downloading")
            self.resolveDestination(for: key, entry: entry, url: stage)
        }
    }

    func download(_ download: WKDownload, willPerformHTTPRedirection response: HTTPURLResponse,
                  newRequest: URLRequest, decisionHandler: @escaping (WKDownload.RedirectPolicy) -> Void) {
        guard let url = newRequest.url, case .success = LocalPreviewURLPolicy.validate(url) else {
            decisionHandler(.cancel)
            stopDownload(for: ObjectIdentifier(download), status: "Blocked")
            return
        }
        decisionHandler(.allow)
    }

    func download(_ download: WKDownload, didReceive challenge: URLAuthenticationChallenge,
                  completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            completionHandler(.performDefaultHandling, nil)
        } else { completionHandler(.cancelAuthenticationChallenge, nil) }
    }

    func downloadDidFinish(_ download: WKDownload) {
        let key = ObjectIdentifier(download)
        guard let entry = entries[key] else { return }
        entry.transferFinished = true
        entry.progress?.invalidate()
        entry.progress = nil
        guard let stage = entry.stage, let session, !session.isTornDown else {
            stopDownload(for: key); return
        }
        Task { @MainActor [weak self, weak session] in
            guard let self, let session, self.entries[key] === entry else { return }
            let identity = await Task.detached { BrowserDownloadFinalizer.inspectTarget(stage) }.value
            guard self.entries[key] === entry else { return }
            guard let identity else {
                session.downloadNotice = "Fusion could not verify the downloaded file."
                self.stopDownload(for: key, status: "Failed")
                return
            }
            entry.stageIdentity = identity
            guard identity.size <= entry.expectedBytes else {
                self.blockOversizedDownload(for: key)
                return
            }
            guard self.isAgentTransferValid(entry, session: session) else {
                self.stopDownload(for: key, status: "Blocked")
                return
            }
            guard let window = session.webView.window else {
                session.downloadNotice = "Download completed without a visible Save window. Cancel to discard the temporary file."
                self.retainStage(for: entry)
                return
            }
            let downloads = stage.deletingLastPathComponent()
            session.recordDownload(entry.id, filename: entry.suggestedFilename, status: "Saving")
            let panel = NSSavePanel()
            panel.directoryURL = downloads
            panel.nameFieldStringValue = entry.suggestedFilename
            panel.canCreateDirectories = false
            panel.message = "Save downloaded file in Downloads"
            entry.savePanel = panel
            let response = await withCheckedContinuation { continuation in
                panel.beginSheetModal(for: window) { continuation.resume(returning: $0) }
            }
            entry.savePanel = nil
            guard self.entries[key] === entry else { return }
            guard response == .OK, let target = panel.url,
                  !session.isTornDown,
                  self.isAgentTransferValid(entry, session: session) else {
                session.downloadNotice = "Download was cancelled."
                self.stopDownload(for: key, status: "Not Saved")
                return
            }
            let targetIsInDownloads = await Task.detached {
                target.deletingLastPathComponent().standardizedFileURL == downloads.standardizedFileURL
            }.value
            guard self.entries[key] === entry else { return }
            guard targetIsInDownloads, !session.isTornDown, self.isAgentTransferValid(entry, session: session) else {
                self.stopDownload(for: key, status: "Not Saved")
                return
            }
            let expected = await Task.detached { BrowserDownloadFinalizer.inspectTarget(target) }.value
            guard self.entries[key] === entry else { return }
            guard !session.isTornDown, self.isAgentTransferValid(entry, session: session) else {
                self.cancelDownload(entry.id); return
            }
            if expected != nil {
                let alert = NSAlert()
                alert.messageText = "Replace existing download?"
                alert.informativeText = "The current file will be retained as a backup in Downloads."
                BrowserDecisionAlert.configure(alert, allow: "Replace", deny: "Cancel")
                entry.replacementAlert = alert
                let choice = await withCheckedContinuation { continuation in
                    BrowserDecisionAlert.beginSheet(alert, for: window) { continuation.resume(returning: $0) }
                }
                entry.replacementAlert = nil
                guard self.entries[key] === entry else { return }
                guard choice == .alertFirstButtonReturn, !session.isTornDown,
                      self.isAgentTransferValid(entry, session: session) else {
                    session.downloadNotice = "Download was not saved."
                    self.stopDownload(for: key, status: "Not Saved")
                    return
                }
                // Recheck after the user's review; a changed target is never silently replaced.
                let current = await Task.detached { BrowserDownloadFinalizer.inspectTarget(target) }.value
                guard self.entries[key] === entry else { return }
                guard self.isAgentTransferValid(entry, session: session) else {
                    self.stopDownload(for: key, status: "Blocked")
                    return
                }
                guard current == expected else {
                    session.downloadNotice = "The destination changed. Cancel to discard the temporary file."
                    self.retainStage(for: entry)
                    return
                }
            }
            guard self.entries[key] === entry else { return }
            guard self.isAgentTransferValid(entry, session: session) else {
                self.stopDownload(for: key, status: "Blocked")
                return
            }
            entry.finalizing = true
            session.recordDownload(entry.id, filename: entry.suggestedFilename, status: "Finalizing")
            let cancellation = entry.cancellation
            let permit = entry.agent?.permit
            let expiresAt = entry.agent?.expiresAt
            let now = session.browserTransferNow
            let outcome = await Task.detached {
                BrowserDownloadFinalizer.finalize(stage: stage, target: target, replacing: expected, stagedAs: identity,
                    authorize: {
                        cancellation.permitsWork() && (permit?.authorize() ?? true) &&
                            (expiresAt.map { now() < $0 } ?? true)
                    })
            }.value
            entry.finalizing = false
            guard self.entries[key] === entry else {
                self.discardStage(for: entry)
                return
            }
            guard !session.isTornDown else { self.cancelDownload(entry.id); return }
            if !self.isAgentTransferValid(entry, session: session) {
                switch outcome {
                case .saved, .replaced: break // Report a known commit without restoring agent authority.
                default: self.cancelDownload(entry.id); return
                }
            }
            switch outcome {
            case .saved:
                session.downloadNotice = "Downloaded \(target.lastPathComponent) to Downloads."
                session.recordDownload(entry.id, filename: target.lastPathComponent, status: "Saved")
            case .replaced(let backup):
                session.downloadNotice = "Downloaded \(target.lastPathComponent). Previous file retained as \(backup.lastPathComponent)."
                session.recordDownload(entry.id, filename: target.lastPathComponent, status: "Saved")
            case .destinationExists, .changed, .unavailable:
                session.downloadNotice = "Fusion could not confirm the save. Check Downloads or cancel to discard any remaining temporary download."
                self.retainStage(for: entry)
                return
            }
            self.removeEntry(forKey: key)
            self.releaseReservation(for: entry)
        }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        guard let entry = removeEntry(forKey: ObjectIdentifier(download)) else { return }
        entry.cancellation.cancel()
        session?.recordDownload(entry.id, filename: entry.suggestedFilename, status: "Failed")
        session?.downloadNotice = "The download failed."
        discardStage(for: entry)
    }

    private func blockOversizedDownload(for key: ObjectIdentifier) {
        guard entries[key] != nil else { return }
        session?.downloadNotice = "This download exceeds the allowed size. The maximum is 2 GB."
        stopDownload(for: key, status: "Blocked: Download is too large")
    }

    private func blockFullStaging(for key: ObjectIdentifier) {
        session?.downloadNotice = "Downloads awaiting Save have reached the 2 GB limit. Save or cancel a download. Temporary files retained after an interruption also count."
        stopDownload(for: key, status: "Blocked: Download staging is full")
    }

    private func retainStage(for entry: Entry) {
        entry.needsSave = true
        session?.recordDownload(entry.id, filename: entry.suggestedFilename, status: "Needs Save")
    }

    private func discardStage(for entry: Entry) {
        guard let stage = entry.stage else {
            releaseReservation(for: entry)
            return
        }
        let identity = entry.stageIdentity
        Task { @MainActor [self] in
            let discarded = await Task.detached {
                BrowserDownloadFinalizer.discardStage(stage, matching: identity)
            }.value
            if discarded {
                releaseReservation(for: entry)
            } else {
                session?.downloadNotice = "Fusion could not remove the temporary download from Downloads."
            }
        }
    }

    private func releaseReservation(for entry: Entry) {
        Self.reservedStagingBytes -= entry.reservedBytes
        if let stage = entry.stage { Self.activeStagePaths.remove(stage.path) }
        entry.reservedBytes = 0
    }

    @discardableResult private func removeEntry(forKey key: ObjectIdentifier) -> Entry? {
        let entry = entries.removeValue(forKey: key)
        entry?.expiration?.cancel()
        entry?.progress?.invalidate()
        return entry
    }

    private func resolveDestination(for key: ObjectIdentifier, entry: Entry, url: URL?) {
        guard entries[key] === entry else { return }
        let completion = entry.destinationDecision
        entry.destinationDecision = nil
        if url == nil {
            removeEntry(forKey: key)
            discardStage(for: entry)
        }
        completion?(url)
    }

    private func isAgentTransferValid(_ entry: Entry, session: LocalPreviewSession) -> Bool {
        guard let source = entry.agent else { return true }
        return session.browserTransferReviewEpoch == entry.reviewEpoch &&
            session.canContinueBrowserAgentTransfer(source)
    }

    private func dismissPrompts(for entry: Entry) {
        if let panel = entry.savePanel { panel.sheetParent?.endSheet(panel, returnCode: .cancel) }
        if let alert = entry.replacementAlert {
            alert.window.sheetParent?.endSheet(alert.window, returnCode: .cancel)
        }
        entry.savePanel = nil
        entry.replacementAlert = nil
    }

    private static func safeName(_ proposed: String) -> String {
        let leaf = (proposed as NSString).lastPathComponent
        let trimmed = String(leaf.prefix(180)).trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed == "." || trimmed == ".." ? "download" : trimmed
    }
}
