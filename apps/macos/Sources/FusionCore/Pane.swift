import Foundation

public enum PaneKind: String, CaseIterable, Codable, Hashable, Sendable {
    case chat
    case code
    case browser
    case terminal
    case localWorker
}

/// The identity belongs to an instance, not its kind. Two chat panes must never
/// acquire the same draft or view state merely because they have the same kind.
public struct PaneInstance: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let kind: PaneKind

    public init(id: UUID = UUID(), kind: PaneKind) {
        self.id = id
        self.kind = kind
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case kind
    }

    public init(from decoder: Decoder) throws {
        try rejectUnexpectedKeys(in: decoder, allowing: ["id", "kind"])
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        kind = try container.decode(PaneKind.self, forKey: .kind)
    }
}

/// Restore only a known schema. Silently ignoring future data could overwrite
/// fields this build cannot preserve when the layout is next saved.
func rejectUnexpectedKeys(in decoder: Decoder, allowing allowed: Set<String>) throws {
    let container = try decoder.container(keyedBy: PersistedKey.self)
    let unexpected = Set(container.allKeys.map(\.stringValue)).subtracting(allowed)
    guard unexpected.isEmpty else {
        throw DecodingError.dataCorrupted(.init(
            codingPath: decoder.codingPath,
            debugDescription: "Unrecognized layout fields: \(unexpected.sorted().joined(separator: ", "))."
        ))
    }
}

private struct PersistedKey: CodingKey {
    let stringValue: String
    let intValue: Int? = nil

    init?(stringValue: String) {
        self.stringValue = stringValue
    }

    init?(intValue: Int) {
        return nil
    }
}
