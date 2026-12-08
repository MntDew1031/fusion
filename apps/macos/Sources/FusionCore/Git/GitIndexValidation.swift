import CryptoKit
import Foundation

/// Compatibility validation for a complete SHA-1 index observation. It grants no
/// filesystem authority and does not prove object availability, currentness or a
/// clean worktree. The native caller still owns bounded reads and its sandbox.
public enum GitIndexValidation {
    public static let maximumBytes = 64 * 1_048_576
    public static let maximumEntries = 200_000
    public static let maximumPathBytes = 4_096
    public static let maximumExtensions = 64
    /// Version-four path compression can expand far beyond the input size.
    /// Projection has its own aggregate bound; ordinary read validation does not
    /// retain paths and keeps its existing compatibility domain.
    public static let maximumProjectedPathBytes = 16 * 1_048_576

    public enum Rejection: Error, Equatable, Sendable {
        case tooLarge, malformed, checksum, unsupportedVersion
        case splitIndex, sparseIndex, submodules, requiredExtension
    }

    public struct Summary: Equatable, Sendable {
        public let version: UInt32
        public let entryCount: Int
        public let hasConflicts: Bool
        public let hasIntentToAdd: Bool
    }

    public struct Entry: Equatable, Sendable {
        public let rawPath: Data
        public let mode: UInt32
        public let objectID: Data
        public let stage: UInt8
        public let assumeValid: Bool
        public let intentToAdd: Bool
    }

    /// Opaque extension identity, not an interpretation or rewrite permission.
    /// Mutation callers must separately define which extension semantics they
    /// support; equal entry arrays alone cannot establish a safe index rewrite.
    public struct Extension: Equatable, Sendable {
        public let signature: Data
        public let byteCount: Int
        public let payloadSHA256: Data
    }

    public struct Projection: Equatable, Sendable {
        public let summary: Summary
        public let entries: [Entry]
        public let extensions: [Extension]
    }

    /// Missing index is handled by the repository layer as an unborn/unindexed
    /// state. An existing zero-byte or partially written index is never accepted.
    public static func validate(_ data: Data, check: () throws -> Void = {}) throws -> Summary {
        try parse(data, retainingEntries: false, check: check).summary
    }

    /// Complete byte-exact entry projection from the same validated parser.
    /// Stat/cache fields and physical v4 compression are intentionally excluded.
    /// Returns no partial result on malformed input, overflow or cancellation;
    /// supplies no filesystem authority, freshness or object-availability proof.
    public static func project(_ data: Data, check: () throws -> Void = {}) throws -> Projection {
        try parse(data, retainingEntries: true, check: check)
    }

    private static func parse(_ data: Data, retainingEntries: Bool, check: () throws -> Void) throws -> Projection {
        try check()
        guard data.count <= maximumBytes else { throw Rejection.tooLarge }
        guard data.count >= 32 else { throw Rejection.malformed }
        // SHA-1 is the Git file-format checksum, not an authentication primitive.
        var hash = Insecure.SHA1()
        let end = data.count - 20
        for offset in stride(from: 0, to: end, by: 65_536) {
            try check()
            let startIndex = data.index(data.startIndex, offsetBy: offset)
            let endIndex = data.index(data.startIndex, offsetBy: min(end, offset + 65_536))
            hash.update(data: data[startIndex..<endIndex])
        }
        guard Data(hash.finalize()) == data.suffix(20) else { throw Rejection.checksum }
        try check()
        return try data.withUnsafeBytes { raw in
            var cursor = Cursor(bytes: raw.bindMemory(to: UInt8.self), end: end)
            guard try cursor.take(4) == Data("DIRC".utf8) else { throw Rejection.malformed }
            let version = try cursor.u32()
            guard (2...4).contains(version) else { throw Rejection.unsupportedVersion }
            let count = Int(try cursor.u32())
            guard count <= maximumEntries else { throw Rejection.tooLarge }
            var previous = Data(), previousStage = -1
            var conflicts = false, intent = false
            var invalidNames = false
            var entries: [Entry] = []
            var projectedPathBytes = 0
            for _ in 0..<count {
                try check()
                let entryStart = cursor.offset
                try cursor.skip(24) // ctime, mtime, device and inode
                let mode = try cursor.u32()
                switch mode {
                case 0o100644, 0o100755, 0o120000: break
                case 0o160000: throw Rejection.submodules
                case 0o040000: throw Rejection.sparseIndex
                default: throw Rejection.malformed
                }
                try cursor.skip(12) // uid, gid and file size
                let objectID: Data
                if retainingEntries { objectID = try cursor.take(20) }
                else { try cursor.skip(20); objectID = Data() }
                let flags = try cursor.u16()
                let stage = Int((flags >> 12) & 3)
                var entryIntent = false
                if flags & 0x4000 != 0 {
                    guard version >= 3 else { throw Rejection.malformed }
                    let extended = try cursor.u16()
                    guard extended & ~UInt16(0x6000) == 0 else { throw Rejection.malformed }
                    guard extended & 0x4000 == 0 else { throw Rejection.sparseIndex }
                    if extended & 0x2000 != 0 {
                        guard stage == 0 else { throw Rejection.malformed }
                        intent = true
                        entryIntent = true
                    }
                }
                let name: Data
                if version == 4 {
                    let strip = try cursor.stripCount()
                    guard strip <= previous.count else { throw Rejection.malformed }
                    name = previous.prefix(previous.count - strip) + (try cursor.name())
                } else {
                    name = try cursor.name()
                    let padding = (8 - (cursor.offset - entryStart) % 8) % 8
                    guard try cursor.take(padding).allSatisfy({ $0 == 0 }) else { throw Rejection.malformed }
                }
                // Split indexes may encode empty replacement names. Finish the
                // bounded framing walk so their required extension yields an
                // explicit unsupported-format result, rather than calling an
                // otherwise valid split index corrupt.
                do { try validateName(name) }
                catch Rejection.malformed { invalidNames = true }
                guard Int(flags & 0x0fff) == min(name.count, 0x0fff) else { throw Rejection.malformed }
                if name == previous {
                    if stage <= previousStage || previousStage <= 0 { invalidNames = true }
                } else if !previous.isEmpty {
                    if !previous.lexicographicallyPrecedes(name) { invalidNames = true }
                }
                conflicts = conflicts || stage != 0
                if retainingEntries {
                    guard name.count <= maximumProjectedPathBytes - projectedPathBytes else {
                        throw Rejection.tooLarge
                    }
                    projectedPathBytes += name.count
                    entries.append(Entry(rawPath: name, mode: mode, objectID: objectID,
                                         stage: UInt8(stage), assumeValid: flags & 0x8000 != 0,
                                         intentToAdd: entryIntent))
                }
                previous = name; previousStage = stage
            }
            var extensions = Set<Data>()
            var projectedExtensions: [Extension] = []
            while cursor.offset < end {
                try check()
                guard extensions.count < maximumExtensions else { throw Rejection.tooLarge }
                let signature = try cursor.take(4)
                let size = Int(try cursor.u32())
                guard extensions.insert(signature).inserted else { throw Rejection.malformed }
                if signature == Data("link".utf8) { throw Rejection.splitIndex }
                if signature == Data("sdir".utf8) { throw Rejection.sparseIndex }
                guard let first = signature.first, (65...90).contains(first) else { throw Rejection.requiredExtension }
                // Uppercase extensions are optional optimization/undo data. Git
                // validates their payload under its read sandbox; no payload is
                // treated as a path or used to skip this validator's entry walk.
                let payloadStart = cursor.offset
                try cursor.skip(size)
                if retainingEntries {
                    var payloadHash = SHA256()
                    for offset in stride(from: payloadStart, to: cursor.offset, by: 65_536) {
                        try check()
                        let count = min(65_536, cursor.offset - offset)
                        let chunk = UnsafeRawBufferPointer(rebasing: raw[offset..<(offset + count)])
                        payloadHash.update(bufferPointer: chunk)
                    }
                    projectedExtensions.append(Extension(signature: signature, byteCount: size,
                                                          payloadSHA256: Data(payloadHash.finalize())))
                }
            }
            try check()
            guard !invalidNames else { throw Rejection.malformed }
            return Projection(summary: Summary(version: version, entryCount: count,
                                               hasConflicts: conflicts, hasIntentToAdd: intent),
                              entries: entries, extensions: projectedExtensions)
        }
    }

    private static func validateName(_ name: Data) throws {
        guard !name.isEmpty else { throw Rejection.malformed }
        guard name.count <= maximumPathBytes else { throw Rejection.tooLarge }
        for component in name.split(separator: 47, omittingEmptySubsequences: false) {
            let lower = component.map { (65...90).contains($0) ? $0 + 32 : $0 }
            guard !component.isEmpty, lower != [46], lower != [46, 46], lower != [46, 103, 105, 116] else {
                throw Rejection.malformed
            }
        }
    }

    private struct Cursor {
        let bytes: UnsafeBufferPointer<UInt8>
        let end: Int
        var offset = 0

        mutating func skip(_ count: Int) throws {
            guard count >= 0, count <= end - offset else { throw Rejection.malformed }
            offset += count
        }
        mutating func take(_ count: Int) throws -> Data {
            let start = offset
            try skip(count)
            return Data(bytes[start..<offset])
        }
        mutating func byte() throws -> UInt8 {
            guard offset < end else { throw Rejection.malformed }
            defer { offset += 1 }
            return bytes[offset]
        }
        mutating func u16() throws -> UInt16 { (UInt16(try byte()) << 8) | UInt16(try byte()) }
        mutating func u32() throws -> UInt32 {
            var value: UInt32 = 0
            for _ in 0..<4 { value = (value << 8) | UInt32(try byte()) }
            return value
        }
        mutating func name() throws -> Data {
            let start = offset
            while offset < end {
                if try byte() == 0 { return Data(bytes[start..<(offset - 1)]) }
                guard offset - start <= maximumPathBytes else { throw Rejection.tooLarge }
            }
            throw Rejection.malformed
        }
        mutating func stripCount() throws -> Int {
            var digit = try byte(), value = Int(digit & 0x7f)
            while digit & 0x80 != 0 {
                // Git's offset encoding adds one before each continuation shift.
                // A strip count larger than any permitted prior path is invalid;
                // the small bound also prevents arithmetic/continuation overflow.
                guard value < maximumPathBytes >> 7 else { throw Rejection.malformed }
                digit = try byte()
                value = ((value + 1) << 7) | Int(digit & 0x7f)
            }
            guard value <= maximumPathBytes else { throw Rejection.malformed }
            return value
        }
    }
}
