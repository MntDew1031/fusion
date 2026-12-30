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

    struct ChatOwner: Equatable {
        let paneID: UUID
        let threadID: UUID?
        let selection: UInt64
        let sideChatID: UUID?

        init(paneID: UUID, threadID: UUID?, selection: UInt64, sideChatID: UUID? = nil) {
            self.paneID = paneID
            self.threadID = threadID
            self.selection = selection
            self.sideChatID = sideChatID
        }

        func matches(_ other: Self) -> Bool {
            guard paneID == other.paneID, sideChatID == other.sideChatID else { return false }
            if let threadID { return threadID == other.threadID }
            return selection == other.selection
        }
    }

    private var creationOrder: [UUID] = []
    private var owners: [UUID: ChatOwner] = [:]
    private var privatePanes: Set<UUID> = []
    private let profileID: String

    init(profileID: String = "default") {
        self.profileID = profileID
    }

    var agentSession: LocalPreviewSession? {
        guard !isRetired, let agentPaneID, let session = sessions[agentPaneID],
              session.browserAuthority.grant != nil else { return nil }
        return session
    }

    func associate(_ paneID: UUID, with owner: ChatOwner?, privateTab: Bool = false) {
        owners[paneID] = owner
        if privateTab { privatePanes.insert(paneID) }
    }

    func owner(of paneID: UUID) -> ChatOwner? { owners[paneID] }

    func visibleTab(for owner: ChatOwner, preferred: UUID? = nil, isVisible: (UUID) -> Bool) -> UUID? {
        func matches(_ paneID: UUID) -> Bool {
            owners[paneID]?.matches(owner) == true && isVisible(paneID)
        }
        if let preferred, matches(preferred) { return preferred }
        if let agentPaneID, matches(agentPaneID) { return agentPaneID }
        return owners.keys.filter(matches).min { $0.uuidString < $1.uuidString }
    }

    func reusableTab(for owner: ChatOwner, preferred: UUID?, atCapacity: Bool) -> UUID? {
        if let owned = visibleTab(for: owner, preferred: preferred, isVisible: { sessions[$0] != nil }) {
            return owned
        }
        let oldestBlank = creationOrder.first { id in
            guard let session = sessions[id] else { return false }
            return !session.isLoading && session.addressInput.isEmpty &&
                (session.currentURL == nil || session.currentURL?.absoluteString == "about:blank")
        }
        return oldestBlank ?? (atCapacity ? creationOrder.first : nil)
    }

    func reuseForAgentOpening(_ paneID: UUID, owner: ChatOwner) throws {
        guard let session = sessions[paneID] else { throw NativeBrowserAuthority.Failure.unavailable }
        try session.browserAuthority.requireAgentControl()
        try reserveAgentPane(paneID)
        session.stopBrowserAgentAccess()
        if !session.isAgentOwned || owners[paneID]?.matches(owner) != true {
            // The pane remains part of the layout. The next chat gets its own
            // private web storage, document, history and access grant.
            session.tearDown()
            sessions[paneID] = nil
        }
        associate(paneID, with: owner, privateTab: true)
    }

    func requireAgentOpeningAvailable() throws {
        guard !isRetired else { throw NativeBrowserAuthority.Failure.unavailable }
        guard sessions.values.allSatisfy({ $0.browserAuthority.pending == nil }),
              drainingSessions.allSatisfy({ $0.browserAuthority.pending == nil }) else { throw NativeBrowserAuthority.Failure.busy }
    }

    func reserveAgentPane(_ paneID: UUID) throws {
        guard sessions[paneID] != nil else { throw NativeBrowserAuthority.Failure.unavailable }
        try requireAgentOpeningAvailable()
        drainingSessions.removeAll()
        for (id, session) in sessions where id != paneID { session.stopBrowserAgentAccess() }
        agentPaneID = paneID
    }

    func target(for paneID: UUID, owner: ChatOwner,
                approvalOwner: NativeBrowserAuthority.TransferApprovalOwner) throws -> NativeBrowserSendTarget {
        guard let session = sessions[paneID], session.isBrowserAgentVisible(), session.canAllowBrowserAgent else {
            throw NativeBrowserAuthority.Failure.unavailable
        }
        try reserveAgentPane(paneID)
        owners[paneID] = owner
        if session.browserAuthority.grant?.tabScoped != true {
            try session.allowBrowserAgentOnCurrentSite(tabScoped: true)
        }
        return try session.captureBrowserAgentTarget(transferApprovalOwner: approvalOwner)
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

    func stopAgentAccess(keepSelectedTab: Bool = false) {
        if !keepSelectedTab, let agentPaneID { owners[agentPaneID] = nil }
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
        let session = LocalPreviewSession(paneID: paneID, profileID: profileID, isAgentOwned: privatePanes.contains(paneID))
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
        if !creationOrder.contains(paneID) { creationOrder.append(paneID) }
        return session
    }

    func retire(paneIDs: Set<UUID>) {
        creationOrder.removeAll(where: paneIDs.contains)
        for id in paneIDs {
            owners[id] = nil
            privatePanes.remove(id)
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
        creationOrder.removeAll()
        owners.removeAll()
        privatePanes.removeAll()
    }
}
