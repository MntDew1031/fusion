import Foundation

struct NativeVaultSyncPreparedOperation: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case batch, applyMigration, undoMigration, setSourceOfTruth }

    let id: String
    let kind: Kind
    let body: Data
    let issuer: String
    let owner: String

    static func validID(_ value: String) -> Bool {
        value.utf8.count == 50 &&
            value.range(of: #"^[1-9][0-9]{12}:[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$"#,
                        options: .regularExpression) != nil
    }
}

enum NativeVaultSyncOperationOutcome: Sendable {
    case batch(NativeVaultSyncBatchResult)
    case migrationApplied(NativeVaultSyncMigrationApply)
    case migrationUndone
    case sourceOfTruth(NativeVaultSyncSettings)
    case migrationConflict(NativeVaultSyncSettings)
    case authorityConflict(NativeVaultSyncSettings)
    case checkpointMissing
}

struct NativeVaultSyncSettings: Decodable, Equatable, Sendable {
    enum SourceOfTruth: String, Codable, Sendable { case mac, hosted }
    enum PreferredResolution: String, Decodable, Sendable {
        case reviewMac = "review_mac"
        case keepHosted = "keep_hosted"
    }

    let sourceOfTruth: SourceOfTruth
    let preferredResolution: PreferredResolution

    private enum CodingKeys: String, CodingKey { case sourceOfTruth, preferredResolution }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        sourceOfTruth = try fields.decode(SourceOfTruth.self, forKey: .sourceOfTruth)
        preferredResolution = try fields.decode(PreferredResolution.self, forKey: .preferredResolution)
        guard (sourceOfTruth == .mac) == (preferredResolution == .reviewMac) else {
            throw NativeVaultSyncError.invalidResponse
        }
    }
}

struct NativeVaultSyncSnapshotPage: Decodable, Sendable {
    let snapshotId: UUID
    let capturedAt: Int
    let expiresAt: Int
    let notes: [NativeVaultSyncNote]
    let hasMore: Bool
    let nextPageToken: String?
    let cursor: String?

    func validate(limit: Int, requestedToken: String?) throws {
        guard capturedAt >= 0, expiresAt > capturedAt, expiresAt - capturedAt <= 900_000,
              notes.count <= limit, Set(notes.map(\.path)).count == notes.count
        else { throw NativeVaultSyncError.invalidResponse }
        if hasMore {
            guard cursor == nil, !notes.isEmpty, let nextPageToken, (1...100).contains(nextPageToken.utf8.count),
                  nextPageToken != requestedToken else { throw NativeVaultSyncError.invalidResponse }
        } else {
            guard nextPageToken == nil, let cursor, (1...512).contains(cursor.utf8.count)
            else { throw NativeVaultSyncError.invalidResponse }
        }
        try notes.forEach { try $0.validate() }
    }
}
