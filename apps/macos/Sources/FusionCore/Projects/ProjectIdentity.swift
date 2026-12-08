import Foundation

/// Device-local identity; never derived from a hosted identity or credential.
public struct LocalProfileID: Hashable, Codable, Sendable {
    public let rawValue: UUID
    public init(_ rawValue: UUID = UUID()) { self.rawValue = rawValue }
    public init(from decoder: Decoder) throws { rawValue = try decoder.singleValueContainer().decode(UUID.self) }
    public func encode(to encoder: Encoder) throws { var value = encoder.singleValueContainer(); try value.encode(rawValue) }
}

/// A record identifier, not a durable filesystem object identity or access lease.
public struct ProjectGrantID: Hashable, Codable, Sendable {
    public let rawValue: UUID
    public init(_ rawValue: UUID = UUID()) { self.rawValue = rawValue }
    public init(from decoder: Decoder) throws { rawValue = try decoder.singleValueContainer().decode(UUID.self) }
    public func encode(to encoder: Encoder) throws { var value = encoder.singleValueContainer(); try value.encode(rawValue) }
}

public enum ProjectAccessMode: String, Codable, Sendable { case readOnly, readWrite }
public enum ProjectGrantPersistence: String, Sendable {
    case sessionOnly, remembered, rememberedWithAgentReading
    public static let defaultChoice = Self.sessionOnly
    public var isRemembered: Bool { self != .sessionOnly }
    public var remembersAgentReading: Bool { self == .rememberedWithAgentReading }
}

/// Presentation state is runtime-only. Decoding a bookmark never proves continuity.
public enum ProjectGrantState: Equatable, Sendable {
    case sessionOnly, remembered, needsReselection, unavailable
    public static let initial = Self.sessionOnly
}

/// Constant errors intentionally contain no raw filename, path, bookmark or identity.
public enum ProjectError: String, Error, Equatable, Sendable, LocalizedError {
    case cancelled, permissionLost, rootMissing, directoryChanged, unsupportedVolume
    case metadataCorrupt, unsupportedMetadataSchema, profileConflict, rootContinuityUnproven
    case invalidName, invalidPath, invalidEntry, invalidPage, invalidCursor, invalidRevision, invalidTimestamp
    case wrongOwner, readOnlyRequired, duplicateGrantID
    case bookmarkByteLimit, documentByteLimit, rememberedGrantLimit, displayNameByteLimit, identityByteLimit
    case nameByteLimit, pathByteLimit, pathDepthLimit, pageEntryLimit, rawEntryLimit, workBudgetExceeded
    case windowEnumerationLimit, globalEnumerationLimit, windowQueueLimit, globalQueueLimit
    case rootScopeLimit, windowCursorLimit, globalCursorLimit, fileDescriptorLimit
    case windowNodeLimit, globalNodeLimit, retainedPayloadLimit

    public var errorDescription: String? {
        switch self {
        case .cancelled: return "The project operation was cancelled."
        case .permissionLost: return "Read-only folder access is unavailable. Select the folder again."
        case .rootMissing: return "The selected folder is unavailable."
        case .directoryChanged: return "The folder changed. Restart this listing."
        case .unsupportedVolume: return "This folder's storage is not supported for local browsing."
        case .metadataCorrupt: return "Saved project metadata is invalid and has been preserved."
        case .unsupportedMetadataSchema: return "Saved project metadata uses an unsupported version and has been preserved."
        case .profileConflict: return "Another local profile owns saved projects. Close local roots before reloading that profile."
        case .rootContinuityUnproven: return "Select the folder again before browsing its contents."
        case .wrongOwner: return "The project record belongs to a different local profile."
        case .readOnlyRequired: return "Only explicitly remembered read-only access is supported."
        case .invalidCursor: return "This listing continuation is no longer valid. Restart the folder."
        case .bookmarkByteLimit, .documentByteLimit, .rememberedGrantLimit, .displayNameByteLimit, .identityByteLimit,
             .nameByteLimit, .pathByteLimit, .pathDepthLimit, .pageEntryLimit, .rawEntryLimit, .workBudgetExceeded,
             .windowEnumerationLimit, .globalEnumerationLimit, .windowQueueLimit, .globalQueueLimit,
             .rootScopeLimit, .windowCursorLimit, .globalCursorLimit, .fileDescriptorLimit,
             .windowNodeLimit, .globalNodeLimit, .retainedPayloadLimit:
            return "A local project capacity limit was reached. Close or collapse folders and retry."
        default: return "The local project data is invalid."
        }
    }
}
