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
            "A workspace supports at most \(WorkspaceLayout.maximumPaneCount) panes. Close a pane before adding another."
        case .cannotCloseLastPane:
            "Keep at least one pane open in the workspace."
        case .unknownPane:
            "The selected pane is no longer in this workspace."
        case .invalidDestinationIndex:
            "The requested pane position is outside this workspace."
        case .invalidPaneCount:
            "A workspace must contain between \(WorkspaceLayout.minimumPaneCount) and \(WorkspaceLayout.maximumPaneCount) panes."
        case .duplicatePaneID:
            "Every workspace pane must have a distinct identity."
        }
    }
}

/// Per-window pane metadata. This type owns no global state, file contents,
/// credentials, or execution authority. All operations preserve its invariants.
public struct WorkspaceLayout: Codable, Equatable, Sendable {
    public static let minimumPaneCount = 1
    public static let maximumPaneCount = 5
    public static let currentSchemaVersion = 3

    public private(set) var panes: [PaneInstance]
    public private(set) var focusedPaneID: UUID
    public private(set) var workPanel: WorkspaceWorkPanel
    public private(set) var splitPaneID: UUID?
    public private(set) var poppedPanes: [UUID: WorkspacePaneFrame] = [:]

    public var workTabs: [PaneInstance] { panes.filter { $0.id != workPanel.primaryPaneID } }
    public var isWorkPanelVisible: Bool { !workTabs.isEmpty && !workPanel.isPanelCollapsed }

    public init(preset: LayoutPreset = .chat) {
        let initialPanes = preset.paneKinds.map { PaneInstance(kind: $0) }
        panes = initialPanes
        focusedPaneID = initialPanes[0].id
        workPanel = Self.initialPanel(panes: initialPanes, focusedPaneID: focusedPaneID)
    }

    public init(panes: [PaneInstance], focusedPaneID: UUID, workPanel: WorkspaceWorkPanel? = nil,
                splitPaneID: UUID? = nil, poppedPanes: [UUID: WorkspacePaneFrame] = [:]) throws {
        try Self.validate(panes: panes, focusedPaneID: focusedPaneID)
        self.panes = panes
        self.focusedPaneID = focusedPaneID
        let panel = workPanel ?? Self.initialPanel(panes: panes, focusedPaneID: focusedPaneID)
        try Self.validate(panel: panel, panes: panes, focusedPaneID: focusedPaneID, splitPaneID: splitPaneID)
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

    @discardableResult
    public mutating func add(_ kind: PaneKind) throws -> PaneInstance {
        guard panes.count < Self.maximumPaneCount else {
            throw WorkspaceLayoutError.paneLimitReached
        }
        let pane = PaneInstance(kind: kind)
        panes.append(pane)
        focusedPaneID = pane.id
        workPanel = try WorkspaceWorkPanel(primaryPaneID: workPanel.primaryPaneID, selectedTabID: pane.id)
        return pane
    }

    public mutating func close(id: UUID) throws {
        let index = try index(of: id)
        guard panes.count > Self.minimumPaneCount else {
            throw WorkspaceLayoutError.cannotCloseLastPane
        }
        let oldTabs = workTabs
        let removedTabIndex = oldTabs.firstIndex { $0.id == id }
        panes.remove(at: index)
        poppedPanes.removeValue(forKey: id)
        let primary = workPanel.primaryPaneID == id
            ? (workPanel.selectedTabID.flatMap { candidate in panes.first { $0.id == candidate }?.id } ?? panes[0].id)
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
        var saved = self
        saved.poppedPanes.removeAll()
        return saved
    }

    /// Reuse this window's live pane identities. Retain additional panes as
    /// tabs so switching a project cannot close an editor, chat or terminal.
    public func restoringProjectArrangement(_ saved: Self) throws -> Self {
        let template = saved.restoringLegacyTaskPanesAsChats()
        var unused = panes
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
        guard arrangement.count <= Self.maximumPaneCount else { throw WorkspaceLayoutError.paneLimitReached }
        guard let primary = identities[template.workPanel.primaryPaneID],
              let focus = identities[template.focusedPaneID] else { throw WorkspaceLayoutError.invalidWorkPanel }
        let selected = template.workPanel.selectedTabID.flatMap { identities[$0] }
        let panel = try WorkspaceWorkPanel(primaryPaneID: primary, selectedTabID: selected ?? unused.first?.id,
                                           isPanelCollapsed: template.workPanel.isPanelCollapsed ||
                                               (selected == nil && !unused.isEmpty))
        return try Self(panes: arrangement, focusedPaneID: focus, workPanel: panel,
                        splitPaneID: template.splitPaneID.flatMap { identities[$0] }, poppedPanes: poppedPanes)
    }

    /// Match each requested kind to the next existing instance of that kind.
    /// Reapplying a preset therefore does not reset draft/selection identities.
    public mutating func apply(preset: LayoutPreset) {
        var available = Dictionary(grouping: panes, by: \.kind)
        let replacement = preset.paneKinds.map { kind in
            if let existing = available[kind]?.first {
                available[kind]?.removeFirst()
                return existing
            }
            return PaneInstance(kind: kind)
        }
        panes = replacement
        let retainedIDs = Set(replacement.map(\.id))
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
                                 splitPaneID: UUID?) throws {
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

    private static func validate(panes: [PaneInstance], focusedPaneID: UUID) throws {
        guard (minimumPaneCount...maximumPaneCount).contains(panes.count) else {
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
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.currentSchemaVersion, forKey: .schemaVersion)
        try container.encode(panes, forKey: .panes)
        try container.encode(focusedPaneID, forKey: .focusedPaneID)
        try container.encode(workPanel, forKey: .workPanel)
        try container.encodeIfPresent(splitPaneID, forKey: .splitPaneID)
        if !poppedPanes.isEmpty { try container.encode(poppedPanes, forKey: .poppedPanes) }
    }
}
