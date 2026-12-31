import Foundation

public enum WorkspaceLayoutError: Error, Equatable, LocalizedError, Sendable {
    case invalidWorkPanel
    case paneLimitReached
    case cannotCloseLastPane
    case unknownPane(UUID)
    case invalidDestinationIndex(Int)
    case invalidPaneCount(Int)
    case duplicatePaneID(UUID)

    public var errorDescription: String? {
        switch self {
        case .invalidWorkPanel:
            "The work panel does not match the workspace panes and focus."
        case .paneLimitReached:
            "A workspace supports at most \(WorkspaceLayout.maximumPaneCount) personal panes and four private browser tabs per chat."
        case .cannotCloseLastPane:
            "Keep at least one pane open in the workspace."
        case .unknownPane:
            "The selected pane is no longer in this workspace."
        case .invalidDestinationIndex:
            "The requested pane position is outside this workspace."
        case .invalidPaneCount:
            "A workspace must contain between \(WorkspaceLayout.minimumPaneCount) and \(WorkspaceLayout.maximumPaneCount) personal panes."
        case .duplicatePaneID:
            "Every workspace pane must have a distinct identity."
        }
    }
}

fileprivate enum WorkspaceAgentConversationKey: Hashable {
    case thread(UUID, sideChatID: UUID?)
    case pane(UUID, sideChatID: UUID?)
}

/// Inert attribution for a private browser pane. It does not restore or grant
/// browser control after a window is reopened.
public struct WorkspaceAgentBrowserOwner: Codable, Equatable, Hashable, Sendable {
    public let chatPaneID: UUID
    public let threadID: UUID?
    public let sideChatID: UUID?

    public init(chatPaneID: UUID, threadID: UUID?, sideChatID: UUID? = nil) {
        self.chatPaneID = chatPaneID
        self.threadID = threadID
        self.sideChatID = sideChatID
    }

    public func sharesConversation(with other: Self) -> Bool {
        conversationKey == other.conversationKey
    }

    fileprivate var conversationKey: WorkspaceAgentConversationKey {
        if let threadID { return .thread(threadID, sideChatID: sideChatID) }
        return .pane(chatPaneID, sideChatID: sideChatID)
    }
}

/// Exact runtime arrangement stored only in the new private sidecar. The main
/// presentation continues to encode the 533-compatible user-pane projection.
public struct WorkspaceAgentBrowserLayoutSnapshot: Codable, Equatable, Sendable {
    public let panes: [PaneInstance]
    public let focusedPaneID: UUID
    public let workPanel: WorkspaceWorkPanel
    public let splitPaneID: UUID?
    public let poppedPanes: [UUID: WorkspacePaneFrame]
    public let agentBrowserOwners: [UUID: WorkspaceAgentBrowserOwner]

    public init(layout: WorkspaceLayout) {
        panes = layout.panes
        focusedPaneID = layout.focusedPaneID
        workPanel = layout.workPanel
        splitPaneID = layout.splitPaneID
        poppedPanes = layout.poppedPanes
        agentBrowserOwners = layout.agentBrowserOwners
    }

    public func restoring(base: WorkspaceLayout) throws -> WorkspaceLayout {
        let restored = try WorkspaceLayout(panes: panes, focusedPaneID: focusedPaneID,
            workPanel: workPanel, splitPaneID: splitPaneID, poppedPanes: poppedPanes,
            agentBrowserOwners: agentBrowserOwners)
        guard restored.userPaneProjection == base, !agentBrowserOwners.isEmpty else {
            throw WorkspaceLayoutError.invalidWorkPanel
        }
        return restored
    }
}

/// Per-window pane metadata. This type owns no global state, file contents,
/// credentials, or execution authority. All operations preserve its invariants.
public struct WorkspaceLayout: Codable, Equatable, Sendable {
    public static let minimumPaneCount = 1
    public static let maximumPaneCount = 5
    public static let maximumAgentBrowsersPerConversation = 4
    public static let currentSchemaVersion = 3

    public private(set) var panes: [PaneInstance]
    public private(set) var focusedPaneID: UUID
    public private(set) var workPanel: WorkspaceWorkPanel
    public private(set) var splitPaneID: UUID?
    public private(set) var poppedPanes: [UUID: WorkspacePaneFrame] = [:]
    public private(set) var agentBrowserOwners: [UUID: WorkspaceAgentBrowserOwner] = [:]

    public var workTabs: [PaneInstance] { panes.filter { $0.id != workPanel.primaryPaneID } }
    public var userPaneCount: Int { panes.count - agentBrowserOwners.count }
    public var isWorkPanelVisible: Bool { !workTabs.isEmpty && !workPanel.isPanelCollapsed }

    public init(preset: LayoutPreset = .chat) {
        let initialPanes = preset.paneKinds.map { PaneInstance(kind: $0) }
        panes = initialPanes
        focusedPaneID = initialPanes[0].id
        workPanel = Self.initialPanel(panes: initialPanes, focusedPaneID: focusedPaneID)
    }

    public init(panes: [PaneInstance], focusedPaneID: UUID, workPanel: WorkspaceWorkPanel? = nil,
                splitPaneID: UUID? = nil, poppedPanes: [UUID: WorkspacePaneFrame] = [:],
                agentBrowserOwners: [UUID: WorkspaceAgentBrowserOwner] = [:]) throws {
        try Self.validate(panes: panes, focusedPaneID: focusedPaneID, agentBrowserOwners: agentBrowserOwners)
        self.panes = panes
        self.focusedPaneID = focusedPaneID
        self.agentBrowserOwners = agentBrowserOwners
        let panel = workPanel ?? Self.initialPanel(panes: panes, focusedPaneID: focusedPaneID)
        try Self.validate(panel: panel, panes: panes, focusedPaneID: focusedPaneID,
                          splitPaneID: splitPaneID, agentBrowserOwners: agentBrowserOwners)
        self.workPanel = panel
        self.splitPaneID = splitPaneID
        guard Set(poppedPanes.keys).isSubset(of: Set(panes.map(\.id))) else {
            throw WorkspaceLayoutError.invalidWorkPanel
        }
        self.poppedPanes = poppedPanes
    }

    /// Presentation-only restoration; task journals and private checkouts are
    /// separate from pane metadata and retain their own identities.
    public func restoringLegacyTaskPanesAsChats() -> Self {
        var restored = self
        restored.panes = panes.map { pane in
            pane.kind == .localWorker ? PaneInstance(id: pane.id, kind: .chat) : pane
        }
        return restored
    }

    public func agentBrowserCount(for owner: WorkspaceAgentBrowserOwner) -> Int {
        agentBrowserOwners.values.filter { $0.sharesConversation(with: owner) }.count
    }

    @discardableResult
    public mutating func addAgentBrowser(owner: WorkspaceAgentBrowserOwner) throws -> PaneInstance {
        guard panes.contains(where: { $0.id == owner.chatPaneID && $0.kind == .chat && agentBrowserOwners[$0.id] == nil }) else {
            throw WorkspaceLayoutError.unknownPane(owner.chatPaneID)
        }
        guard agentBrowserCount(for: owner) < Self.maximumAgentBrowsersPerConversation else {
            throw WorkspaceLayoutError.paneLimitReached
        }
        let pane = PaneInstance(kind: .browser)
        panes.append(pane)
        agentBrowserOwners[pane.id] = owner
        focusedPaneID = pane.id
        workPanel = try WorkspaceWorkPanel(primaryPaneID: workPanel.primaryPaneID, selectedTabID: pane.id)
        return pane
    }

    @discardableResult
    public mutating func add(_ kind: PaneKind) throws -> PaneInstance {
        guard userPaneCount < Self.maximumPaneCount else {
            throw WorkspaceLayoutError.paneLimitReached
        }
        let pane = PaneInstance(kind: kind)
        panes.append(pane)
        focusedPaneID = pane.id
        workPanel = try WorkspaceWorkPanel(primaryPaneID: workPanel.primaryPaneID, selectedTabID: pane.id)
        return pane
    }

    public mutating func close(id: UUID) throws {
        _ = try index(of: id)
        guard agentBrowserOwners[id] != nil || userPaneCount > Self.minimumPaneCount else {
            throw WorkspaceLayoutError.cannotCloseLastPane
        }
        if agentBrowserOwners[id] == nil {
            for agentID in agentBrowserOwners.filter({ $0.value.chatPaneID == id }).map(\.key) {
                try close(id: agentID)
            }
        }
        let index = try index(of: id)
        let oldTabs = workTabs
        let removedTabIndex = oldTabs.firstIndex { $0.id == id }
        panes.remove(at: index)
        agentBrowserOwners.removeValue(forKey: id)
        poppedPanes.removeValue(forKey: id)
        let primary = workPanel.primaryPaneID == id
            ? (workPanel.selectedTabID.flatMap { candidate in
                panes.first { $0.id == candidate && agentBrowserOwners[$0.id] == nil }?.id
            } ?? panes.first { agentBrowserOwners[$0.id] == nil }!.id)
            : workPanel.primaryPaneID
        let tabs = panes.filter { $0.id != primary }
        if splitPaneID == id || tabs.count < 2 { splitPaneID = nil }
        let available = tabs.filter { $0.id != splitPaneID }
        let selection: UUID?
        if let current = workPanel.selectedTabID, available.contains(where: { $0.id == current }) {
            selection = current
        } else if !available.isEmpty {
            selection = available[min(removedTabIndex ?? 0, available.count - 1)].id
        } else { selection = nil }
        if focusedPaneID == id {
            focusedPaneID = workPanel.primaryPaneID == id ? primary : (selection ?? primary)
        }
        let collapsed = tabs.isEmpty || workPanel.isPanelCollapsed
        if collapsed { focusedPaneID = primary }
        workPanel = try WorkspaceWorkPanel(primaryPaneID: primary, selectedTabID: selection,
                                           isPanelCollapsed: collapsed)
    }

    /// `destinationIndex` is the pane's final zero-based position, not a drop
    /// insertion offset. Moving left or right uses the same semantics.
    public mutating func move(id: UUID, to destinationIndex: Int) throws {
        let sourceIndex = try index(of: id)
        guard panes.indices.contains(destinationIndex) else {
            throw WorkspaceLayoutError.invalidDestinationIndex(destinationIndex)
        }
        guard sourceIndex != destinationIndex else { return }
        let pane = panes.remove(at: sourceIndex)
        panes.insert(pane, at: destinationIndex)
    }

    public mutating func focus(_ id: UUID) throws {
        _ = try index(of: id)
        focusedPaneID = id
        if id == splitPaneID, workPanel.isPanelCollapsed {
            try setWorkPanelCollapsed(false)
        } else if id != workPanel.primaryPaneID && id != splitPaneID {
            workPanel = try WorkspaceWorkPanel(primaryPaneID: workPanel.primaryPaneID, selectedTabID: id)
        }
    }

    /// Pin a second work tab below the selected tab. Only presentation changes.
    public mutating func setSplitPane(_ id: UUID?) throws {
        guard let id else {
            if focusedPaneID == splitPaneID { focusedPaneID = workPanel.selectedTabID ?? workPanel.primaryPaneID }
            splitPaneID = nil
            return
        }
        guard let other = workTabs.first(where: { $0.id != id }),
              workTabs.contains(where: { $0.id == id }) else { throw WorkspaceLayoutError.invalidWorkPanel }
        let selected = workPanel.selectedTabID == id ? other.id : workPanel.selectedTabID
        workPanel = try WorkspaceWorkPanel(primaryPaneID: workPanel.primaryPaneID, selectedTabID: selected)
        splitPaneID = id
        focusedPaneID = id
    }

    public mutating func selectWorkTab(_ id: UUID) throws {
        guard id != workPanel.primaryPaneID else { throw WorkspaceLayoutError.invalidWorkPanel }
        try focus(id)
    }

    public mutating func setWorkPanelCollapsed(_ collapsed: Bool) throws {
        workPanel = try WorkspaceWorkPanel(primaryPaneID: workPanel.primaryPaneID,
            selectedTabID: workPanel.selectedTabID, isPanelCollapsed: collapsed)
        if collapsed { focusedPaneID = workPanel.primaryPaneID }
    }

    /// Role exchange retains pane order, IDs, and all content owners.
    public mutating func useAsPrimary(_ id: UUID) throws {
        _ = try index(of: id)
        guard id != workPanel.primaryPaneID else { return }
        let oldPrimary = workPanel.primaryPaneID
        if splitPaneID == id { splitPaneID = nil }
        workPanel = try WorkspaceWorkPanel(primaryPaneID: id, selectedTabID: oldPrimary,
                                           isPanelCollapsed: workPanel.isPanelCollapsed)
        focusedPaneID = id
    }

    public mutating func setPoppedPane(_ id: UUID, frame: WorkspacePaneFrame?) throws {
        _ = try index(of: id)
        poppedPanes[id] = frame
    }

    /// Store the arrangement only. Pop-outs remain owned by the window that opened them.
    public var projectArrangement: Self {
        var saved = userPaneProjection
        saved.poppedPanes.removeAll()
        return saved
    }

    /// The primary presentation remains readable by build 533, including when
    /// the runtime has private agent tabs selected or popped out.
    public var userPaneProjection: Self {
        guard !agentBrowserOwners.isEmpty else { return self }
        let userPanes = panes.filter { agentBrowserOwners[$0.id] == nil }
        let userIDs = Set(userPanes.map(\.id))
        let primary = agentBrowserOwners[workPanel.primaryPaneID] == nil
            ? workPanel.primaryPaneID : (userPanes.first(where: { $0.kind == .chat }) ?? userPanes[0]).id
        let userTabs = userPanes.filter { $0.id != primary }
        let split = userTabs.count >= 2 ? splitPaneID.flatMap { userIDs.contains($0) && $0 != primary ? $0 : nil } : nil
        let tabs = userPanes.filter { $0.id != primary && $0.id != split }
        let selected = workPanel.selectedTabID.flatMap { userIDs.contains($0) && $0 != primary && $0 != split ? $0 : nil }
            ?? tabs.first?.id
        let panel = try! WorkspaceWorkPanel(primaryPaneID: primary, selectedTabID: selected,
            isPanelCollapsed: workPanel.isPanelCollapsed || userPanes.count == 1)
        let focus = userIDs.contains(focusedPaneID) &&
            (focusedPaneID == primary || focusedPaneID == split || focusedPaneID == selected)
            ? focusedPaneID : (selected ?? primary)
        return try! Self(panes: userPanes, focusedPaneID: panel.isPanelCollapsed ? primary : focus,
            workPanel: panel, splitPaneID: split,
            poppedPanes: poppedPanes.filter { userIDs.contains($0.key) })
    }

    /// Reuse this window's live pane identities. Retain additional panes as
    /// tabs so switching a project cannot close an editor, chat or terminal.
    public func restoringProjectArrangement(_ saved: Self) throws -> Self {
        let template = saved.userPaneProjection.restoringLegacyTaskPanesAsChats()
        var unused = panes.filter { agentBrowserOwners[$0.id] == nil }
        var identities: [UUID: UUID] = [:]
        var arrangement: [PaneInstance] = []
        for pane in template.panes {
            let instance: PaneInstance
            if let index = unused.firstIndex(where: { $0.kind == pane.kind }) {
                instance = unused.remove(at: index)
            } else {
                instance = PaneInstance(kind: pane.kind)
            }
            identities[pane.id] = instance.id
            arrangement.append(instance)
        }
        arrangement += unused
        let availableUserIDs = Set(arrangement.map(\.id))
        let retainedAgents = panes.filter { pane in
            agentBrowserOwners[pane.id].map { availableUserIDs.contains($0.chatPaneID) } == true
        }
        arrangement += retainedAgents
        guard arrangement.count - retainedAgents.count <= Self.maximumPaneCount else {
            throw WorkspaceLayoutError.paneLimitReached
        }
        guard let primary = identities[template.workPanel.primaryPaneID],
              let focus = identities[template.focusedPaneID] else { throw WorkspaceLayoutError.invalidWorkPanel }
        let selected = template.workPanel.selectedTabID.flatMap { identities[$0] }
        let panel = try WorkspaceWorkPanel(primaryPaneID: primary,
                                           selectedTabID: selected ?? unused.first?.id ?? retainedAgents.first?.id,
                                           isPanelCollapsed: template.workPanel.isPanelCollapsed ||
                                               (selected == nil && !unused.isEmpty))
        return try Self(panes: arrangement, focusedPaneID: focus, workPanel: panel,
                        splitPaneID: template.splitPaneID.flatMap { identities[$0] }, poppedPanes: poppedPanes,
                        agentBrowserOwners: agentBrowserOwners.filter { availableUserIDs.contains($0.value.chatPaneID) })
    }

    /// Match each requested kind to the next existing instance of that kind.
    /// Reapplying a preset therefore does not reset draft/selection identities.
    public mutating func apply(preset: LayoutPreset) {
        var available = Dictionary(grouping: panes.filter { agentBrowserOwners[$0.id] == nil }, by: \.kind)
        let replacement = preset.paneKinds.map { kind in
            if let existing = available[kind]?.first {
                available[kind]?.removeFirst()
                return existing
            }
            return PaneInstance(kind: kind)
        }
        let userIDs = Set(replacement.map(\.id))
        let retainedAgents = panes.filter { pane in
            agentBrowserOwners[pane.id].map { userIDs.contains($0.chatPaneID) } == true
        }
        panes = replacement + retainedAgents
        agentBrowserOwners = agentBrowserOwners.filter { userIDs.contains($0.value.chatPaneID) }
        let retainedIDs = Set(panes.map(\.id))
        poppedPanes = poppedPanes.filter { retainedIDs.contains($0.key) }
        splitPaneID = nil
        if !panes.contains(where: { $0.id == focusedPaneID }) {
            focusedPaneID = panes[0].id
        }
        workPanel = Self.initialPanel(panes: panes, focusedPaneID: focusedPaneID)
    }

    private static func initialPanel(panes: [PaneInstance], focusedPaneID: UUID) -> WorkspaceWorkPanel {
        let primary = panes.first { $0.kind == .chat } ?? panes[0]
        let tabs = panes.filter { $0.id != primary.id }
        let selected = tabs.first { $0.id == focusedPaneID }?.id ?? tabs.first?.id
        // All IDs come from validated/generated distinct pane instances.
        return try! WorkspaceWorkPanel(primaryPaneID: primary.id, selectedTabID: selected)
    }

    private static func validate(panel: WorkspaceWorkPanel, panes: [PaneInstance], focusedPaneID: UUID,
                                 splitPaneID: UUID?,
                                 agentBrowserOwners: [UUID: WorkspaceAgentBrowserOwner]) throws {
        guard panes.contains(where: { $0.id == panel.primaryPaneID }) else { throw WorkspaceLayoutError.invalidWorkPanel }
        let tabs = panes.filter { $0.id != panel.primaryPaneID }
        guard splitPaneID == nil || tabs.contains(where: { $0.id == splitPaneID && $0.id != panel.selectedTabID }),
              tabs.isEmpty ? panel.selectedTabID == nil : tabs.contains(where: { $0.id == panel.selectedTabID }),
              focusedPaneID == panel.primaryPaneID ||
                (!panel.isPanelCollapsed && (focusedPaneID == panel.selectedTabID || focusedPaneID == splitPaneID))
        else { throw WorkspaceLayoutError.invalidWorkPanel }
    }

    private func index(of id: UUID) throws -> Int {
        guard let index = panes.firstIndex(where: { $0.id == id }) else {
            throw WorkspaceLayoutError.unknownPane(id)
        }
        return index
    }

    private static func validate(panes: [PaneInstance], focusedPaneID: UUID,
                                 agentBrowserOwners: [UUID: WorkspaceAgentBrowserOwner]) throws {
        guard panes.count >= minimumPaneCount,
              (minimumPaneCount...maximumPaneCount).contains(panes.count - agentBrowserOwners.count) else {
            throw WorkspaceLayoutError.invalidPaneCount(panes.count)
        }
        var seen = Set<UUID>()
        for pane in panes {
            guard seen.insert(pane.id).inserted else {
                throw WorkspaceLayoutError.duplicatePaneID(pane.id)
            }
        }
        guard seen.contains(focusedPaneID) else {
            throw WorkspaceLayoutError.unknownPane(focusedPaneID)
        }
        let kinds = Dictionary(uniqueKeysWithValues: panes.map { ($0.id, $0.kind) })
        for (id, owner) in agentBrowserOwners {
            guard kinds[id] == .browser, kinds[owner.chatPaneID] == .chat,
                  agentBrowserOwners[owner.chatPaneID] == nil else { throw WorkspaceLayoutError.invalidWorkPanel }
        }
        var conversationCounts: [WorkspaceAgentConversationKey: Int] = [:]
        for owner in agentBrowserOwners.values {
            let key = owner.conversationKey
            conversationCounts[key, default: 0] += 1
            guard conversationCounts[key, default: 0] <= maximumAgentBrowsersPerConversation else {
                throw WorkspaceLayoutError.paneLimitReached
            }
        }
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case panes
        case focusedPaneID
        case workPanel
        case splitPaneID
        case poppedPanes
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decode(Int.self, forKey: .schemaVersion)
        guard (1...Self.currentSchemaVersion).contains(version) else {
            throw DecodingError.dataCorruptedError(
                forKey: .schemaVersion,
                in: container,
                debugDescription: "Unsupported workspace layout schema version \(version)."
            )
        }

        var fields: Set<String> = ["schemaVersion", "panes", "focusedPaneID"]
        if version >= 2 { fields.insert("workPanel") }
        if version >= 3 { fields.formUnion(["splitPaneID", "poppedPanes"]) }
        try rejectUnexpectedKeys(in: decoder, allowing: fields)

        var paneContainer = try container.nestedUnkeyedContainer(forKey: .panes)
        var decodedPanes: [PaneInstance] = []
        while !paneContainer.isAtEnd {
            guard decodedPanes.count < Self.maximumPaneCount else {
                throw DecodingError.dataCorruptedError(
                    in: paneContainer,
                    debugDescription: "The restored workspace exceeds the maximum pane count."
                )
            }
            decodedPanes.append(try paneContainer.decode(PaneInstance.self))
        }
        let paneIDs = Set(decodedPanes.map(\.id))
        var focus = try container.decode(UUID.self, forKey: .focusedPaneID)
        var panel = version == 1 ? nil : try container.decode(WorkspaceWorkPanel.self, forKey: .workPanel)
        var split = try container.decodeIfPresent(UUID.self, forKey: .splitPaneID)
        if let decoded = panel, paneIDs.contains(decoded.primaryPaneID) {
            if let splitID = split, !paneIDs.contains(splitID) {
                split = nil
            }
            if let selection = decoded.selectedTabID, !paneIDs.contains(selection) {
                var tabs = decodedPanes.filter { $0.id != decoded.primaryPaneID && $0.id != split }
                if tabs.isEmpty, split != nil {
                    split = nil
                    tabs = decodedPanes.filter { $0.id != decoded.primaryPaneID }
                }
                let restoredSelection = tabs.first(where: { $0.id == focus })?.id ?? tabs.first?.id
                panel = try WorkspaceWorkPanel(primaryPaneID: decoded.primaryPaneID,
                    selectedTabID: restoredSelection, isPanelCollapsed: decoded.isPanelCollapsed)
            }
            if !paneIDs.contains(focus) { focus = decoded.primaryPaneID }
        } else if version == 1, !paneIDs.contains(focus), let first = decodedPanes.first {
            focus = first.id
        }
        do {
            try self.init(panes: decodedPanes, focusedPaneID: focus, workPanel: panel, splitPaneID: split,
                          poppedPanes: container.decodeIfPresent([UUID: WorkspacePaneFrame].self, forKey: .poppedPanes) ?? [:])
        } catch {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: error.localizedDescription,
                underlyingError: error
            ))
        }
    }

    public func encode(to encoder: Encoder) throws {
        let saved = userPaneProjection
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.currentSchemaVersion, forKey: .schemaVersion)
        try container.encode(saved.panes, forKey: .panes)
        try container.encode(saved.focusedPaneID, forKey: .focusedPaneID)
        try container.encode(saved.workPanel, forKey: .workPanel)
        try container.encodeIfPresent(saved.splitPaneID, forKey: .splitPaneID)
        if !saved.poppedPanes.isEmpty { try container.encode(saved.poppedPanes, forKey: .poppedPanes) }
    }
}
