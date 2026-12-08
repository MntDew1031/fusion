import Foundation

/// Presentation only. Pane instances and their lifetimes remain in WorkspaceLayout.
public struct WorkspaceWorkPanel: Codable, Equatable, Sendable {
    public let primaryPaneID: UUID
    public let selectedTabID: UUID?
    public let isPanelCollapsed: Bool

    public init(primaryPaneID: UUID, selectedTabID: UUID?, isPanelCollapsed: Bool = false) throws {
        guard selectedTabID != primaryPaneID else { throw WorkspaceLayoutError.invalidWorkPanel }
        self.primaryPaneID = primaryPaneID
        self.selectedTabID = selectedTabID
        self.isPanelCollapsed = isPanelCollapsed
    }

    private enum CodingKeys: String, CodingKey { case primaryPaneID, selectedTabID, isPanelCollapsed }
    public init(from decoder: Decoder) throws {
        try rejectUnexpectedKeys(in: decoder, allowing: ["primaryPaneID", "selectedTabID", "isPanelCollapsed"])
        let values = try decoder.container(keyedBy: CodingKeys.self)
        // Selection is explicitly null for a single-pane layout; omission is corrupt.
        guard values.contains(.selectedTabID) else { throw WorkspaceLayoutError.invalidWorkPanel }
        try self.init(primaryPaneID: values.decode(UUID.self, forKey: .primaryPaneID),
                      selectedTabID: values.decodeIfPresent(UUID.self, forKey: .selectedTabID),
                      isPanelCollapsed: values.decode(Bool.self, forKey: .isPanelCollapsed))
    }
    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(primaryPaneID, forKey: .primaryPaneID)
        try values.encode(selectedTabID, forKey: .selectedTabID)
        try values.encode(isPanelCollapsed, forKey: .isPanelCollapsed)
    }
}
