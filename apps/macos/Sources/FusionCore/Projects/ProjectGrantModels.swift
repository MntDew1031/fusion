import Foundation

/// Persisted folder consent only; this value has no resolved URL or access lease.
public struct ProjectGrantRecord: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: ProjectGrantID
    public let ownerID: LocalProfileID
    public let revision: UInt64
    public let mode: ProjectAccessMode
    /// Durable, explicit consent for restoring model-visible read tools. Folder
    /// bookmark authority alone must never imply that the agent may read it.
    public let allowsAgentReading: Bool
    public let bookmark: Data
    public let displayName: String
    private let createdAtMilliseconds: Int64
    private let updatedAtMilliseconds: Int64
    public var createdAt: Date { Date(timeIntervalSince1970: Double(createdAtMilliseconds) / 1000) }
    public var updatedAt: Date { Date(timeIntervalSince1970: Double(updatedAtMilliseconds) / 1000) }
    public var initialState: ProjectGrantState { .needsReselection }
    public var description: String { "ProjectGrantRecord([redacted])" }
    public var debugDescription: String { description }

    public init(id: ProjectGrantID = ProjectGrantID(), ownerID: LocalProfileID, revision: UInt64,
                mode: ProjectAccessMode = .readOnly, bookmark: Data, displayName: String,
                allowsAgentReading: Bool = false, createdAt: Date, updatedAt: Date) throws {
        guard updatedAt >= createdAt else { throw ProjectError.invalidTimestamp }
        try self.init(id: id, ownerID: ownerID, revision: revision, mode: mode, bookmark: bookmark, displayName: displayName,
                      allowsAgentReading: allowsAgentReading,
                      createdAtMilliseconds: Self.milliseconds(createdAt), updatedAtMilliseconds: Self.milliseconds(updatedAt))
    }

    private init(id: ProjectGrantID, ownerID: LocalProfileID, revision: UInt64, mode: ProjectAccessMode = .readOnly,
                 bookmark: Data, displayName: String, allowsAgentReading: Bool,
                 createdAtMilliseconds: Int64, updatedAtMilliseconds: Int64) throws {
        guard revision > 0 else { throw ProjectError.invalidRevision }
        guard !bookmark.isEmpty else { throw ProjectError.metadataCorrupt }
        guard bookmark.count <= ProjectLimits.maximumBookmarkBytes else { throw ProjectError.bookmarkByteLimit }
        guard !displayName.isEmpty, !displayName.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format
        }) else { throw ProjectError.metadataCorrupt }
        guard displayName.utf8.count <= ProjectLimits.maximumGrantDisplayNameBytes else { throw ProjectError.displayNameByteLimit }
        guard createdAtMilliseconds >= 0, updatedAtMilliseconds >= createdAtMilliseconds else { throw ProjectError.invalidTimestamp }
        self.id = id; self.ownerID = ownerID; self.revision = revision; self.mode = mode
        self.allowsAgentReading = allowsAgentReading
        self.bookmark = bookmark.withUnsafeBytes { Data($0) }
        self.displayName = displayName
        self.createdAtMilliseconds = createdAtMilliseconds; self.updatedAtMilliseconds = updatedAtMilliseconds
    }

    /// Normalize once at creation; persisted equality never depends on floating-point Date roundtrips.
    private static func milliseconds(_ date: Date) throws -> Int64 {
        let value = (date.timeIntervalSince1970 * 1000).rounded()
        guard value.isFinite, date.timeIntervalSince1970 >= 0, value < Double(Int64.max) else { throw ProjectError.invalidTimestamp }
        return Int64(value)
    }

    private enum CodingKeys: String, CodingKey {
        case id, ownerID, revision, mode, bookmark, displayName, allowsAgentReading, createdAt, updatedAt
    }
    public init(from decoder: Decoder) throws {
        do {
            let keys = try decoder.container(keyedBy: ProjectMetadataKey.self)
            let actual = Set(keys.allKeys.map(\.stringValue))
            let legacy: Set<String> = ["id", "ownerID", "revision", "mode", "bookmark", "displayName", "createdAt", "updatedAt"]
            guard actual == legacy || actual == legacy.union(["allowsAgentReading"]) else {
                throw ProjectError.metadataCorrupt
            }
            let values = try decoder.container(keyedBy: CodingKeys.self)
            guard let mode = ProjectAccessMode(rawValue: try values.decode(String.self, forKey: .mode)) else {
                throw ProjectError.readOnlyRequired
            }
            try self.init(id: values.decode(ProjectGrantID.self, forKey: .id),
                          ownerID: values.decode(LocalProfileID.self, forKey: .ownerID),
                          revision: values.decode(UInt64.self, forKey: .revision), mode: mode,
                          bookmark: values.decode(Data.self, forKey: .bookmark),
                          displayName: values.decode(String.self, forKey: .displayName),
                          allowsAgentReading: try values.decodeIfPresent(Bool.self, forKey: .allowsAgentReading) ?? false,
                          createdAtMilliseconds: values.decode(Int64.self, forKey: .createdAt),
                          updatedAtMilliseconds: values.decode(Int64.self, forKey: .updatedAt))
        } catch let error as ProjectError { throw error }
        catch { throw ProjectError.metadataCorrupt }
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id); try values.encode(ownerID, forKey: .ownerID)
        try values.encode(revision, forKey: .revision); try values.encode(mode, forKey: .mode)
        try values.encode(bookmark, forKey: .bookmark); try values.encode(displayName, forKey: .displayName)
        try values.encode(allowsAgentReading, forKey: .allowsAgentReading)
        try values.encode(createdAtMilliseconds, forKey: .createdAt); try values.encode(updatedAtMilliseconds, forKey: .updatedAt)
    }
}

/// The only M3a persisted schema. Session-only grants and continuity claims are absent.
public struct ProjectGrantDocument: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let currentSchemaVersion = 3
    public let schemaVersion: Int
    public let profileID: LocalProfileID
    public let revision: UInt64
    public let grants: [ProjectGrantRecord]
    public var description: String { "ProjectGrantDocument(schema: \(schemaVersion), grants: \(grants.count))" }
    public var debugDescription: String { description }

    public init(profileID: LocalProfileID, revision: UInt64, grants: [ProjectGrantRecord]) throws {
        guard revision > 0 else { throw ProjectError.invalidRevision }
        guard grants.count <= ProjectLimits.maximumRememberedGrants else { throw ProjectError.rememberedGrantLimit }
        guard grants.allSatisfy({ $0.ownerID == profileID }) else { throw ProjectError.wrongOwner }
        guard Set(grants.map(\.id)).count == grants.count else { throw ProjectError.duplicateGrantID }
        self.schemaVersion = Self.currentSchemaVersion
        self.profileID = profileID; self.revision = revision; self.grants = grants
        _ = try encoded()
    }

    /// Storage must use this byte codec: generic Decoder containers cannot expose duplicate JSON keys.
    public static func decode(_ data: Data) throws -> Self {
        guard data.count <= ProjectLimits.maximumDocumentBytes else { throw ProjectError.documentByteLimit }
        do {
            var structure = ProjectJSONStructure(data)
            try structure.validate()
            let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .millisecondsSince1970
            return try decoder.decode(Self.self, from: data)
        } catch let error as ProjectError { throw error }
        catch { throw ProjectError.metadataCorrupt }
    }

    public func encoded() throws -> Data {
        do {
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]; encoder.dateEncodingStrategy = .millisecondsSince1970
            let data = try encoder.encode(self)
            guard data.count <= ProjectLimits.maximumDocumentBytes else { throw ProjectError.documentByteLimit }
            return data
        } catch let error as ProjectError { throw error }
        catch { throw ProjectError.metadataCorrupt }
    }

    private enum CodingKeys: String, CodingKey { case schemaVersion, profileID, revision, grants }
    public init(from decoder: Decoder) throws {
        do {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            let version = try values.decode(Int.self, forKey: .schemaVersion)
            guard version == 1 || version == 2 || version == Self.currentSchemaVersion else {
                throw ProjectError.unsupportedMetadataSchema
            }
            try rejectProjectKeys(decoder, allowed: ["schemaVersion", "profileID", "revision", "grants"])
            let grants = try values.decode([ProjectGrantRecord].self, forKey: .grants)
            guard version == Self.currentSchemaVersion || grants.allSatisfy({ !$0.allowsAgentReading }) else {
                // Older document schemas never defined durable model-read consent.
                // A planted v3 record field under a legacy discriminator must not
                // turn a remembered bookmark into model-visible authority.
                throw ProjectError.metadataCorrupt
            }
            guard version != 1 || grants.allSatisfy({ $0.mode == .readOnly }) else {
                throw ProjectError.readOnlyRequired
            }
            try self.init(profileID: values.decode(LocalProfileID.self, forKey: .profileID),
                          revision: values.decode(UInt64.self, forKey: .revision),
                          grants: grants)
        } catch let error as ProjectError { throw error }
        catch { throw ProjectError.metadataCorrupt }
    }

    public static func nextRevision(after revision: UInt64) throws -> UInt64 {
        guard revision > 0, revision < UInt64.max else { throw ProjectError.invalidRevision }
        return revision + 1
    }
}

private func rejectProjectKeys(_ decoder: Decoder, allowed: Set<String>) throws {
    let values = try decoder.container(keyedBy: ProjectMetadataKey.self)
    guard Set(values.allKeys.map(\.stringValue)) == allowed else { throw ProjectError.metadataCorrupt }
}

private struct ProjectMetadataKey: CodingKey {
    let stringValue: String
    let intValue: Int? = nil
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}
