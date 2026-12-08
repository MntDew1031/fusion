import CryptoKit
import Darwin
import Foundation
import FusionCore

/// Inert recovery metadata. No decoded record can mint access, a prepared
/// publication permit, or proof that the current repository is unchanged.
/// Checksum detects corruption, not malicious modification by the same user.
enum NativeGitIndexJournalRecord: Codable, Equatable, Sendable {
    struct Payload: Codable, Equatable, Sendable {
        let byteCount: Int
        let sha256: Data
    }
    struct Original: Codable, Equatable, Sendable {
        let identity: Data
        let payload: Payload
    }
    struct Blob: Codable, Equatable, Sendable {
        let objectID: Data
        let content: Payload
    }
    struct Intent: Codable, Equatable, Sendable {
        enum Action: String, Codable, Sendable { case stage, resolve, unstage, unstageHunk }
        let operationID: UUID
        let generation: UUID
        let profileID: UUID
        let projectID: UUID
        let rootIdentity: Data
        let gitIdentity: Data
        let action: Action
        let rawPath: Data
        /// nil means unborn; never an invented empty-tree OID.
        let capturedHead: Data?
        let original: Original?
        let candidate: Payload
        let plannedBlob: Blob?
    }
    struct VerifiedBlob: Codable, Equatable, Sendable {
        enum Disposition: String, Codable, Sendable { case installedNew, reusedExisting }
        let objectID: Data
        let disposition: Disposition
    }
    struct Prepared: Codable, Equatable, Sendable {
        let operationID: UUID
        let intentSHA256: Data
        let lockIdentity: Data
        /// Includes a validated preexisting blob; nil when no blob is required.
        let verifiedBlob: VerifiedBlob?
    }
    struct Committed: Codable, Equatable, Sendable {
        let operationID: UUID
        let preparedSHA256: Data
        let installedIdentity: Data
        let namespaceSynchronized: Bool
    }
    struct Aborted: Codable, Equatable, Sendable {
        let operationID: UUID
        let intentSHA256: Data
        let preparedSHA256: Data?
        /// Only the live owner may append after known precommit cleanup. Restart
        /// inspection cannot manufacture this conclusion from old index bytes.
        let cleanupCompleted: Bool
    }
    case intent(Intent), prepared(Prepared), committed(Committed), aborted(Aborted)

    var filename: String {
        switch self {
        case .intent: "intent.bin"
        case .prepared: "prepared.bin"
        case .committed: "committed.bin"
        case .aborted: "aborted.bin"
        }
    }
}

/// Immutable, versioned, canonical bounded envelope. A canonical JSON payload
/// keeps platform-dependent native stat memory and object layouts off disk.
/// Decode re-encodes exactly: extra/duplicate keys and alternate spellings refuse.
enum NativeGitIndexJournalCodec {
    enum Failure: Error, Equatable { case oversized, truncated, malformed, checksum, noncanonical, invalidGraph }
    static let maximumRecordBytes = 65_536
    private static let magic = Data("FUSGI001".utf8)
    private static let overhead = 8 + 4 + 32

    static func encode(_ record: NativeGitIndexJournalRecord) throws -> Data {
        try validate(record)
        let body = try canonicalBody(record)
        guard body.count <= maximumRecordBytes - overhead else { throw Failure.oversized }
        var result = magic
        let count = UInt32(body.count)
        for shift in stride(from: 0, to: 32, by: 8) { result.append(UInt8(truncatingIfNeeded: count >> shift)) }
        result.append(body)
        result.append(Data(SHA256.hash(data: result)))
        return result
    }
    static func decode(_ bytes: Data) throws -> NativeGitIndexJournalRecord {
        guard bytes.count <= maximumRecordBytes else { throw Failure.oversized }
        guard bytes.count >= overhead else { throw Failure.truncated }
        let data = bytes.withUnsafeBytes { Data($0) } // Explicit bounded rebase for slices.
        guard data.prefix(8) == magic else { throw Failure.malformed }
        let count = (0..<4).reduce(UInt32(0)) { $0 | UInt32(data[8 + $1]) << ($1 * 8) }
        guard count <= maximumRecordBytes - overhead, Int(count) == data.count - overhead else { throw Failure.truncated }
        guard Data(SHA256.hash(data: data.dropLast(32))) == data.suffix(32) else { throw Failure.checksum }
        let body = data.subdata(in: 12..<(12 + Int(count)))
        let result: NativeGitIndexJournalRecord
        do { result = try JSONDecoder().decode(NativeGitIndexJournalRecord.self, from: body) }
        catch { throw Failure.malformed }
        try validate(result)
        guard try canonicalBody(result) == body else { throw Failure.noncanonical }
        return result
    }
    static func digest(_ bytes: Data) -> Data { Data(SHA256.hash(data: bytes)) }
    private static func canonicalBody(_ record: NativeGitIndexJournalRecord) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(record)
    }
    private static func validate(_ record: NativeGitIndexJournalRecord) throws {
        switch record {
        case .intent(let value):
            try identity(value.rootIdentity, type: UInt16(S_IFDIR))
            try identity(value.gitIdentity, type: UInt16(S_IFDIR))
            // Device field is fixed little-endian bytes 1..<5 in identity v1.
            guard value.rootIdentity.dropFirst().prefix(4) == value.gitIdentity.dropFirst().prefix(4) else { throw Failure.malformed }
            do {
                _ = try NativeGitIndexMutationIntent(action: value.action == .stage || value.action == .resolve ? .stage : .unstage,
                    rawPath: value.rawPath, statusOperationID: value.operationID,
                    statusGeneration: value.generation, sessionID: value.operationID)
            } catch { throw Failure.malformed }
            if let head = value.capturedHead { try oid(head) }
            if let original = value.original {
                try identity(original.identity, type: UInt16(S_IFREG))
                guard original.identity.dropFirst().prefix(4) == value.gitIdentity.dropFirst().prefix(4) else { throw Failure.malformed }
                try payload(original.payload, minimum: 32, maximum: GitIndexValidation.maximumBytes)
            }
            try payload(value.candidate, minimum: 32, maximum: GitIndexValidation.maximumBytes)
            if value.action == .unstageHunk {
                guard value.capturedHead != nil, value.original != nil, value.plannedBlob != nil else {
                    throw Failure.malformed
                }
            }
            if let blob = value.plannedBlob {
                guard value.action == .stage || value.action == .resolve || value.action == .unstageHunk else { throw Failure.malformed }
                try oid(blob.objectID); try payload(blob.content, minimum: 0, maximum: NativeGitSelectedFileObservation.maximumBytes)
            }
        case .prepared(let value):
            try hash(value.intentSHA256); try identity(value.lockIdentity, type: UInt16(S_IFREG))
            if let blob = value.verifiedBlob { try oid(blob.objectID) }
        case .committed(let value):
            try hash(value.preparedSHA256); try identity(value.installedIdentity, type: UInt16(S_IFREG))
        case .aborted(let value):
            try hash(value.intentSHA256)
            if let prepared = value.preparedSHA256 { try hash(prepared) }
            guard value.cleanupCompleted else { throw Failure.malformed }
        }
    }
    private static func payload(_ value: NativeGitIndexJournalRecord.Payload, minimum: Int, maximum: Int) throws {
        guard (minimum...maximum).contains(value.byteCount) else { throw Failure.oversized }
        try hash(value.sha256)
    }
    private static func hash(_ value: Data) throws { guard value.count == 32 else { throw Failure.malformed } }
    private static func oid(_ value: Data) throws {
        guard value.count == 20, value.contains(where: { $0 != 0 }) else { throw Failure.malformed }
    }
    private static func identity(_ value: Data, type: UInt16) throws {
        guard value.count == 19, value.first == 1 else { throw Failure.malformed }
        let tail = Array(value.suffix(2))
        guard UInt16(tail[0]) | UInt16(tail[1]) << 8 == type else { throw Failure.malformed }
    }
}

/// Validates links before payload allocation/reading. Files must be supplied as
/// exact fixed-name entries by the independently authenticated storage walker.
/// Unknown records and duplicate terminal outcomes are never ignored.
enum NativeGitIndexJournalGraph {
    enum State: Equatable, Sendable { case allocated, preparedUnknown, committed(namespaceSynchronized: Bool), aborted }
    struct Inspection: Equatable, Sendable {
        let intent: NativeGitIndexJournalRecord.Intent
        let state: State
        let verifiedBlob: NativeGitIndexJournalRecord.VerifiedBlob?
        /// Names permitted alongside the supplied records. Storage rejects other
        /// entries and bounds payload reads before using verifyPayload().
        var payloadNames: Set<String> { intent.original == nil ? ["candidate.index"] : ["candidate.index", "original.index"] }
        /// Count/hash integrity only. The operation must separately validate
        /// index format/delta; restart observation never becomes write authority.
        func verifyPayload(named name: String, bytes: Data) throws {
            let expected: NativeGitIndexJournalRecord.Payload
            if name == "candidate.index" { expected = intent.candidate }
            else if name == "original.index", let original = intent.original { expected = original.payload }
            else { throw NativeGitIndexJournalCodec.Failure.invalidGraph }
            guard bytes.count == expected.byteCount, NativeGitIndexJournalCodec.digest(bytes) == expected.sha256 else {
                throw NativeGitIndexJournalCodec.Failure.checksum
            }
        }
    }
    static func inspect(records: [String: Data]) throws -> Inspection {
        typealias Failure = NativeGitIndexJournalCodec.Failure
        guard (1...3).contains(records.count), let rawIntent = records["intent.bin"],
              case .intent(let intent) = try NativeGitIndexJournalCodec.decode(rawIntent) else { throw Failure.invalidGraph }
        var parsed: [String: NativeGitIndexJournalRecord] = [:]
        for (name, bytes) in records {
            let record = try NativeGitIndexJournalCodec.decode(bytes)
            guard record.filename == name else { throw Failure.invalidGraph }
            parsed[name] = record
        }
        let intentHash = NativeGitIndexJournalCodec.digest(rawIntent)
        var prepared: NativeGitIndexJournalRecord.Prepared?, preparedHash: Data?
        if let raw = records["prepared.bin"] {
            guard case .prepared(let value) = parsed["prepared.bin"], value.operationID == intent.operationID,
                  value.intentSHA256 == intentHash, value.verifiedBlob?.objectID == intent.plannedBlob?.objectID,
                  value.lockIdentity.dropFirst().prefix(4) == intent.gitIdentity.dropFirst().prefix(4) else { throw Failure.invalidGraph }
            prepared = value; preparedHash = NativeGitIndexJournalCodec.digest(raw)
        }
        if let record = parsed["committed.bin"] {
            guard parsed["aborted.bin"] == nil, case .committed(let value) = record,
                  let prepared, value.operationID == intent.operationID,
                  value.preparedSHA256 == preparedHash, value.installedIdentity == prepared.lockIdentity else { throw Failure.invalidGraph }
            return Inspection(intent: intent, state: .committed(namespaceSynchronized: value.namespaceSynchronized), verifiedBlob: prepared.verifiedBlob)
        }
        if let record = parsed["aborted.bin"] {
            guard case .aborted(let value) = record, value.operationID == intent.operationID,
                  value.intentSHA256 == intentHash, value.preparedSHA256 == preparedHash else { throw Failure.invalidGraph }
            return Inspection(intent: intent, state: .aborted, verifiedBlob: prepared?.verifiedBlob)
        }
        return Inspection(intent: intent, state: prepared == nil ? .allocated : .preparedUnknown, verifiedBlob: prepared?.verifiedBlob)
    }
}
