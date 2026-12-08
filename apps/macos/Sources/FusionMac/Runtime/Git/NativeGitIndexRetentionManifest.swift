import CryptoKit
import Darwin
import Foundation

/// Durable intent to remove only a fully verified terminal app-private backup.
/// Embedded records remain data: neither this manifest nor its checksum grants
/// repository access, rollback authority or permission to delete Git objects.
struct NativeGitIndexRetentionManifest: Codable, Equatable, Sendable {
    struct File: Codable, Equatable, Sendable {
        let identity: Data
        let mode: UInt32
        let byteCount: Int
        let modificationSeconds: Int64
        let modificationNanoseconds: Int64
        let changeSeconds: Int64
        let changeNanoseconds: Int64
        let sha256: Data

        init(_ file: NativeGitIndexRecoverySnapshot.File) {
            identity = file.metadata.identity.fileIdentity.bytes; mode = UInt32(file.metadata.mode)
            byteCount = Int(file.metadata.byteCount)
            modificationSeconds = file.metadata.modificationSeconds; modificationNanoseconds = file.metadata.modificationNanoseconds
            changeSeconds = file.metadata.changeSeconds; changeNanoseconds = file.metadata.changeNanoseconds
            sha256 = file.sha256
        }
        func matches(_ file: NativeGitIndexRecoverySnapshot.File) -> Bool { self == Self(file) }
    }
    let version: Int
    let operationID: UUID
    let rootIdentity: Data
    let attemptIdentity: Data
    let records: [String: Data]
    let files: [String: File]

    /// Names are removed in this one order. Inspection accepts only an exact
    /// suffix after a durable manifest exists; arbitrary missing subsets refuse.
    var removalOrder: [String] {
        ["candidate.index", "original.index", "prepared.bin", "intent.bin", "committed.bin", "aborted.bin"].filter { files[$0] != nil }
    }
    func remainingPrefix(names: Set<String>) throws -> Int {
        let order = removalOrder
        guard let count = (0...order.count).first(where: { Set(order.dropFirst($0)) == names }) else {
            throw NativeGitIndexRetentionCodec.Failure.invalidManifest
        }
        return count
    }
}

enum NativeGitIndexRetentionCodec {
    enum Failure: Error, Equatable { case oversized, malformed, checksum, noncanonical, invalidManifest }
    static let maximumBytes = 384 * 1024
    private static let magic = Data("FUSGR001".utf8)
    private static let overhead = 8 + 4 + 32

    static func encode(_ value: NativeGitIndexRetentionManifest) throws -> Data {
        try validate(value)
        let body = try canonical(value)
        guard body.count <= maximumBytes - overhead else { throw Failure.oversized }
        var bytes = magic
        let count = UInt32(body.count)
        for shift in stride(from: 0, to: 32, by: 8) { bytes.append(UInt8(truncatingIfNeeded: count >> shift)) }
        bytes.append(body); bytes.append(Data(SHA256.hash(data: bytes)))
        return bytes
    }
    static func decode(_ bytes: Data) throws -> NativeGitIndexRetentionManifest {
        guard bytes.count <= maximumBytes else { throw Failure.oversized }
        let bytes = bytes.withUnsafeBytes { Data($0) }
        guard bytes.count >= overhead, bytes.prefix(8) == magic else { throw Failure.malformed }
        let count = (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[8 + $1]) << ($1 * 8) }
        guard Int(count) == bytes.count - overhead else { throw Failure.malformed }
        guard Data(SHA256.hash(data: bytes.dropLast(32))) == bytes.suffix(32) else { throw Failure.checksum }
        let body = bytes.subdata(in: 12..<(12 + Int(count)))
        let value: NativeGitIndexRetentionManifest
        do { value = try JSONDecoder().decode(NativeGitIndexRetentionManifest.self, from: body) }
        catch { throw Failure.malformed }
        try validate(value)
        guard try canonical(value) == body else { throw Failure.noncanonical }
        return value
    }
    static func validate(_ value: NativeGitIndexRetentionManifest) throws {
        guard value.version == 1 else { throw Failure.invalidManifest }
        try identity(value.rootIdentity, type: UInt16(S_IFDIR))
        try identity(value.attemptIdentity, type: UInt16(S_IFDIR))
        guard value.rootIdentity.dropFirst().prefix(4) == value.attemptIdentity.dropFirst().prefix(4) else { throw Failure.invalidManifest }
        let graph = try NativeGitIndexJournalGraph.inspect(records: value.records)
        guard graph.intent.operationID == value.operationID,
              graph.state == .aborted || graph.state == .committed(namespaceSynchronized: true),
              Set(value.files.keys) == Set(value.records.keys).union(graph.payloadNames) else { throw Failure.invalidManifest }
        for (name, file) in value.files {
            try identity(file.identity, type: UInt16(S_IFREG))
            guard file.identity.dropFirst().prefix(4) == value.rootIdentity.dropFirst().prefix(4),
                  file.mode == UInt32(S_IFREG | 0o600), file.sha256.count == 32,
                  (0..<1_000_000_000).contains(file.modificationNanoseconds),
                  (0..<1_000_000_000).contains(file.changeNanoseconds) else { throw Failure.invalidManifest }
            if let record = value.records[name] {
                guard file.byteCount == record.count, file.sha256 == NativeGitIndexJournalCodec.digest(record) else { throw Failure.invalidManifest }
            } else {
                let payload: NativeGitIndexJournalRecord.Payload
                if name == "candidate.index" { payload = graph.intent.candidate }
                else if name == "original.index", let original = graph.intent.original { payload = original.payload }
                else { throw Failure.invalidManifest }
                guard file.byteCount == payload.byteCount, file.sha256 == payload.sha256 else { throw Failure.invalidManifest }
            }
        }
    }
    private static func canonical(_ value: NativeGitIndexRetentionManifest) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }
    private static func identity(_ bytes: Data, type: UInt16) throws {
        guard bytes.count == 19, bytes.first == 1 else { throw Failure.invalidManifest }
        let tail = Array(bytes.suffix(2))
        guard UInt16(tail[0]) | UInt16(tail[1]) << 8 == type else { throw Failure.invalidManifest }
    }
}
