import Foundation

/// Inert organization metadata. A project reference never restores filesystem
/// access, authorizes a model tool, or replaces live root identity checks.
public struct NativeChatProjectReference: Codable, Equatable, Hashable, Sendable {
    public let key: String
    public let displayName: String

    public init(key: String, displayName: String) throws {
        guard key.count == 64, key.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              !displayName.isEmpty, displayName.utf8.count <= 256,
              !displayName.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format
              }) else { throw NativeChatLibraryError.corrupt }
        self.key = key
        self.displayName = displayName
    }

    private enum CodingKeys: String, CodingKey { case key, displayName }
    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Field.self)
        guard Set(fields.allKeys.map(\.stringValue)) == ["key", "displayName"] else {
            throw NativeChatLibraryError.corrupt
        }
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(key: values.decode(String.self, forKey: .key),
                      displayName: values.decode(String.self, forKey: .displayName))
    }
    private struct Field: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }
}
