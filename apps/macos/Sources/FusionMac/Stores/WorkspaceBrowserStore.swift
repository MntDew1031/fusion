import Foundation
import FusionCore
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

        var layoutOwner: WorkspaceAgentBrowserOwner {
            .init(chatPaneID: paneID, threadID: threadID, sideChatID: sideChatID)
        }

        func matches(_ other: Self) -> Bool {
            guard paneID == other.paneID, sideChatID == other.sideChatID else { return false }
            if let threadID { return threadID == other.threadID }
            return selection == other.selection
        }
    }

    static let maximumAgentTabsPerChat = 4

    private var creationOrder: [UUID] = []
    private var owners: [UUID: ChatOwner] = [:]
    private var privatePanes: Set<UUID> = []
    private var agentOpenedPanes: Set<UUID> = []
    private var borrowedAgentPanes: Set<UUID> = []
    private var retiredAgentTabs: [UUID: ChatOwner] = [:]
    private let profileID: String

    init(profileID: String = "default") {
        self.profileID = profileID
    }

    var agentSession: LocalPreviewSession? {
        guard !isRetired, let agentPaneID, let session = sessions[agentPaneID],
              session.browserAuthority.grant != nil else { return nil }
        return session
    }

    func associate(_ paneID: UUID, with owner: ChatOwner?, privateTab: Bool = false, agentOpened: Bool = false) {
        owners[paneID] = owner
        if privateTab { privatePanes.insert(paneID) }
        if agentOpened { agentOpenedPanes.insert(paneID) }
    }

    func markAgentOpened(_ paneID: UUID, owner: ChatOwner) {
        associate(paneID, with: owner, privateTab: true, agentOpened: true)
    }

    func agentTabs(for owner: ChatOwner) -> [UUID] {
        creationOrder.filter {
            agentOpenedPanes.contains($0) && sessions[$0] != nil && owners[$0]?.matches(owner) == true
        }
    }

    func wasClosedAgentTab(_ paneID: UUID, for owner: ChatOwner) -> Bool {
        sessions[paneID] == nil && retiredAgentTabs[paneID]?.matches(owner) == true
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

    func reusableTab(for owner: ChatOwner, preferred: UUID?, allowBorrowing: Bool = true) -> UUID? {
        let owned = agentTabs(for: owner)
        if let preferred, owned.contains(preferred) { return preferred }
        if let agentPaneID, owned.contains(agentPaneID) { return agentPaneID }
        if let first = owned.first { return first }
        guard allowBorrowing else { return nil }
        return creationOrder.first { canReuseBorrowedPane($0, for: owner) }
            ?? creationOrder.first { canUseEmptyPane($0, for: owner) }
    }

    private func canUseEmptyPane(_ paneID: UUID, for owner: ChatOwner) -> Bool {
        !agentOpenedPanes.contains(paneID) && owners[paneID].map({ $0.matches(owner) }) != false &&
            sessions[paneID]?.canAcceptFirstAgentPage == true
    }

    private func canReuseBorrowedPane(_ paneID: UUID, for owner: ChatOwner) -> Bool {
        borrowedAgentPanes.contains(paneID) && owners[paneID]?.matches(owner) == true &&
            sessions[paneID]?.canReuseBorrowedAgentPage == true
    }

    func reuseForAgentOpening(_ paneID: UUID, owner: ChatOwner) throws {
        let usesEmptyPane = canUseEmptyPane(paneID, for: owner)
        guard let session = sessions[paneID],
              usesEmptyPane || agentTabs(for: owner).contains(paneID) || canReuseBorrowedPane(paneID, for: owner) else {
            throw NativeBrowserAgentTabError.foreignTab
        }
        try session.browserAuthority.requireAgentControl()
        try reserveAgentPane(paneID, preservingConsent: true)
        session.stopBrowserAgentAccess(cancellingConsent: false)
        if usesEmptyPane {
            // Give the first agent page private web storage while keeping the
            // original pane under the person's control.
            if !session.isAgentOwned {
                session.tearDown()
                sessions[paneID] = nil
            }
            associate(paneID, with: owner, privateTab: true)
            borrowedAgentPanes.insert(paneID)
        }
    }

    func requireAgentOpeningAvailable() throws {
        guard !isRetired else { throw NativeBrowserAuthority.Failure.unavailable }
        guard sessions.values.allSatisfy({ $0.browserAuthority.pending == nil }),
              drainingSessions.allSatisfy({ $0.browserAuthority.pending == nil }) else { throw NativeBrowserAuthority.Failure.busy }
    }

    func reserveAgentPane(_ paneID: UUID, preservingConsent: Bool = false) throws {
        guard sessions[paneID] != nil else { throw NativeBrowserAuthority.Failure.unavailable }
        try requireAgentOpeningAvailable()
        drainingSessions.removeAll()
        for (id, session) in sessions where id != paneID {
            session.stopBrowserAgentAccess(cancellingConsent: !preservingConsent)
        }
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

    func stopAgentAccess(keepSelectedTab: Bool = false, cancellingConsent: Bool = true) {
        if !keepSelectedTab, let agentPaneID, !agentOpenedPanes.contains(agentPaneID) {
            owners[agentPaneID] = nil
        }
        for session in sessions.values { session.stopBrowserAgentAccess(cancellingConsent: cancellingConsent) }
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
            if agentOpenedPanes.remove(id) != nil, let owner = owners[id] {
                retiredAgentTabs[id] = owner
            }
            owners[id] = nil
            privatePanes.remove(id)
            borrowedAgentPanes.remove(id)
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
        agentOpenedPanes.removeAll()
        borrowedAgentPanes.removeAll()
        retiredAgentTabs.removeAll()
    }
}
