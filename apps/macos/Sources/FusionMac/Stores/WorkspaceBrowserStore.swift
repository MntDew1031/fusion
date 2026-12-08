import Foundation
import Observation

/// Window-scoped store managing retained LocalPreviewSession instances by paneID.
@MainActor @Observable
final class WorkspaceBrowserStore {
    private(set) var sessions: [UUID: LocalPreviewSession] = [:]
    private(set) var isRetired: Bool = false
    private(set) var agentPaneID: UUID?
    @ObservationIgnored var onOpenNewTab: ((UUID, URL) -> Void)?
    @ObservationIgnored var onCreateNewTab: ((UUID) -> Void)?
    @ObservationIgnored var onAgentTabAction: ((UUID, String, UUID?, URL?) throws -> NativeBrowserTabAction)?
    @ObservationIgnored var onAgentResize: ((UUID, Int, Int) throws -> Void)?
    @ObservationIgnored var onTransferReview: ((BrowserTransferRequest) async -> Bool)?

    private let profileID: String

    init(profileID: String = "default") {
        self.profileID = profileID
    }

    var agentSession: LocalPreviewSession? {
        guard !isRetired, let agentPaneID, let session = sessions[agentPaneID],
              session.browserAuthority.grant != nil else { return nil }
        return session
    }

    /// One browser owner per window. Switching panes cannot bypass a dispatched
    /// operation whose renderer callback has not yet unwound.
    func allowAgent(on paneID: UUID) throws {
        guard !isRetired, let selected = sessions[paneID] else { throw NativeBrowserAuthority.Failure.unavailable }
        guard sessions.values.allSatisfy({ $0.browserAuthority.pending == nil }),
              drainingSessions.allSatisfy({ $0.browserAuthority.pending == nil }) else { throw NativeBrowserAuthority.Failure.busy }
        drainingSessions.removeAll()
        // Validate the new site before revoking a previous idle owner.
        try selected.allowBrowserAgentOnCurrentSite()
        for (id, session) in sessions where id != paneID { session.stopBrowserAgentAccess() }
        agentPaneID = paneID
    }

    func stopAgentAccess() {
        for session in sessions.values { session.stopBrowserAgentAccess() }
        agentPaneID = nil
    }

    @ObservationIgnored private var drainingSessions: [LocalPreviewSession] = []

    /// Pure read lookup: does not mutate store state during view initialization.
    func session(for paneID: UUID) -> LocalPreviewSession? {
        guard !isRetired else { return nil }
        return sessions[paneID]
    }

    /// Explicit pane lifecycle creation: called by WorkspaceStore when panes are admitted.
    @discardableResult
    func ensureSession(for paneID: UUID) -> LocalPreviewSession? {
        guard !isRetired else { return nil }
        if let existing = sessions[paneID] {
            return existing
        }
        let session = LocalPreviewSession(paneID: paneID, profileID: profileID)
        session.onOpenNewTab = { [weak self] url in self?.onOpenNewTab?(paneID, url) }
        session.performBrowserTabAction = { [weak self] action, tabID, url in
            guard let self, let handler = self.onAgentTabAction else { throw NativeBrowserAuthority.Failure.unavailable }
            return try handler(paneID, action, tabID, url)
        }
        session.performBrowserResize = { [weak self] width, height in
            guard let self, let action = self.onAgentResize else { throw NativeBrowserAuthority.Failure.unavailable }
            try action(paneID, width, height)
        }
        session.onTransferReview = { [weak self] request in
            await self?.onTransferReview?(request) ?? false
        }
        sessions[paneID] = session
        return session
    }

    func retire(paneIDs: Set<UUID>) {
        for id in paneIDs {
            if let session = sessions.removeValue(forKey: id) {
                session.tearDown()
                if session.browserAuthority.pending != nil { drainingSessions.append(session) }
                if agentPaneID == id { agentPaneID = nil }
            }
        }
    }

    func retireAll() {
        guard !isRetired else { return }
        isRetired = true
        agentPaneID = nil
        for session in sessions.values {
            session.tearDown()
        }
        sessions.removeAll()
    }
}
