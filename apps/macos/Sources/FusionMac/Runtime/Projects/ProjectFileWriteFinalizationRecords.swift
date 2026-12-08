import Foundation

/// Inert historical evidence. Construction grants neither cleanup authority nor
/// a result; only the locked session can publish this in the private namespace.
struct ProjectFileWriteFinalizationRecord: Codable, Equatable, Sendable {
    enum State: String, Codable, Sendable { case pending, completed }
    struct Verified: Codable, Equatable, Sendable {
        let identity: ProjectFileWriteRecoveryIdentityV1
        let sha256: String
        let bytes: Data
    }
    let schemaVersion: UInt64
    let recordKind: String
    let generation: UInt64
    let publicationID: String
    let profileIdentity: ProjectFileWriteRecoveryIdentityV1
    let predecessor: ProjectFileWriteRecoveryRecordLinkV1?
    let state: State
    let verified: Verified
}

enum ProjectFileWriteFinalizationCodec {
    static let maximumRecordByteCount = 16_384
    static let currentLeaf = "finalization.v1.json"
    static let nextLeaf = "finalization.next.v1.json"

    static func pending(verified: ProjectFileWriteRecoveryObject,
                        profileIdentity: ProjectFileWriteRecoveryIdentityV1,
                        predecessor: ProjectFileWriteRecoveryObject?) throws -> Data {
        try requirePrivateFile(verified.identity)
        let proof = try ProjectFileWriteRecoveryRecordCodec.inspectVerified(verified.bytes)
        var generation: UInt64 = 1
        if let predecessor {
            try requirePrivateFile(predecessor.identity)
            let old = try decode(predecessor.bytes)
            let oldProof = try ProjectFileWriteRecoveryRecordCodec.inspectVerified(old.verified.bytes)
            guard old.state == .completed, old.generation <= UInt64.max - 2,
                  ProjectFileWriteRecoveryIdentityContinuity.directory(old.profileIdentity, profileIdentity),
                  oldProof.transaction.profileID == proof.transaction.profileID,
                  oldProof.slot.lockIdentity == proof.slot.lockIdentity,
                  oldProof.transaction != proof.transaction else {
                throw ProjectFileWriteRecoveryRecordError.invalidGraph
            }
            generation = old.generation + 1
        }
        let value = ProjectFileWriteFinalizationRecord(schemaVersion: 1,
            recordKind: "finalization", generation: generation,
            publicationID: UUID().uuidString.lowercased(), profileIdentity: profileIdentity,
            predecessor: predecessor.map(link), state: .pending,
            verified: .init(identity: verified.identity,
                sha256: ProjectFileWriteRecoveryStore.sha256(verified.bytes), bytes: verified.bytes))
        try validate(value)
        return try encode(value)
    }

    static func completed(pending: ProjectFileWriteRecoveryObject) throws -> Data {
        try requirePrivateFile(pending.identity)
        let old = try decode(pending.bytes)
        guard old.state == .pending, old.generation < .max else {
            throw ProjectFileWriteRecoveryRecordError.invalidGraph
        }
        let value = ProjectFileWriteFinalizationRecord(schemaVersion: 1,
            recordKind: "finalization", generation: old.generation + 1,
            publicationID: UUID().uuidString.lowercased(), profileIdentity: old.profileIdentity,
            predecessor: link(pending), state: .completed, verified: old.verified)
        try validate(value)
        return try encode(value)
    }

    static func decode(_ bytes: Data) throws -> ProjectFileWriteFinalizationRecord {
        try ProjectFileWriteRecoveryRecordCodec.validateFinalizationJSONStructure(bytes)
        let value: ProjectFileWriteFinalizationRecord
        do { value = try JSONDecoder().decode(ProjectFileWriteFinalizationRecord.self, from: bytes) }
        catch { throw ProjectFileWriteRecoveryRecordError.invalidWire }
        try validate(value)
        guard try encode(value) == bytes else { throw ProjectFileWriteRecoveryRecordError.noncanonical }
        return value
    }

    private static func encode(_ value: ProjectFileWriteFinalizationRecord) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(value)
        guard bytes.count <= maximumRecordByteCount else {
            throw ProjectFileWriteRecoveryRecordError.oversized
        }
        return bytes
    }

    private static func validate(_ value: ProjectFileWriteFinalizationRecord) throws {
        guard value.schemaVersion == 1 else { throw ProjectFileWriteRecoveryRecordError.unsupportedSchema }
        guard value.recordKind == "finalization", value.generation > 0,
              let publication = UUID(uuidString: value.publicationID),
              publication.uuidString.lowercased() == value.publicationID,
              ProjectFileWriteRecoveryStore.privateDirectoryIdentityIsValid(value.profileIdentity),
              value.verified.bytes.count <= ProjectFileWriteRecoveryRecordCodec.maximumRecordByteCount,
              value.verified.sha256 == ProjectFileWriteRecoveryStore.sha256(value.verified.bytes) else {
            throw ProjectFileWriteRecoveryRecordError.invalidSemantic
        }
        try requirePrivateFile(value.verified.identity)
        let proof = try ProjectFileWriteRecoveryRecordCodec.inspectVerified(value.verified.bytes)
        guard value.verified.identity.device == proof.slot.activeIdentity.device,
              value.profileIdentity.device == proof.slot.lockIdentity.device else {
            throw ProjectFileWriteRecoveryRecordError.invalidGraph
        }
        if let predecessor = value.predecessor {
            try requirePrivateFile(predecessor.identity)
            guard value.generation > 1, predecessor.leaf == currentLeaf,
                  predecessor.identity.device == value.profileIdentity.device,
                  predecessor.sha256.utf8.count == 64,
                  predecessor.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                throw ProjectFileWriteRecoveryRecordError.invalidGraph
            }
        } else if value.generation != 1 || value.state != .pending {
            throw ProjectFileWriteRecoveryRecordError.invalidGraph
        }
    }

    private static func link(_ object: ProjectFileWriteRecoveryObject) -> ProjectFileWriteRecoveryRecordLinkV1 {
        .init(identity: object.identity, leaf: currentLeaf,
              sha256: ProjectFileWriteRecoveryStore.sha256(object.bytes))
    }

    private static func requirePrivateFile(_ identity: ProjectFileWriteRecoveryIdentityV1) throws {
        guard identity.kind == .regular, identity.linkCount == 1,
              identity.permissions == 0o600, identity.flags == 0 else {
            throw ProjectFileWriteRecoveryRecordError.invalidGraph
        }
    }
}
