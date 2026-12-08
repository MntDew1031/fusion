import CryptoKit
import Foundation

/// Scratch-only index normalization. Derived caches may be discarded; conflict
/// resolution undo must survive byte-for-byte. This never writes the live index.
public enum GitIndexMutationExtensions {
    public enum Rejection: Error, Equatable, Sendable { case unsupported, changed }

    private static let caches = Set(["TREE", "UNTR", "FSMN", "EOIE", "IEOT"].map { Data($0.utf8) })
    private static let undo = Data("REUC".utf8)

    /// Uses the complete index parser to establish all entry/extension framing.
    /// Copies original entry bytes (including v4 compression), drops only known
    /// derived caches, retains REUC unchanged and recomputes Git's SHA-1 trailer.
    /// Git preparation must separately pin cache regeneration and ignorestat off.
    public static func prepare(_ original: Data, check: () throws -> Void = {}) throws -> Data {
        let projection = try GitIndexValidation.project(original, check: check)
        try admit(projection.extensions, check: check)
        // Validated sizes partition the complete envelope; no second parser or
        // search for signature bytes inside opaque payloads or file names.
        let entryEnd = original.count - 20 - projection.extensions.reduce(0) { $0 + 8 + $1.byteCount }
        var result = Data()
        func append(_ lower: Int, _ upper: Int) throws {
            for offset in stride(from: lower, to: upper, by: 65_536) {
                try check()
                let start = original.index(original.startIndex, offsetBy: offset)
                let end = original.index(original.startIndex, offsetBy: min(upper, offset + 65_536))
                result.append(original[start..<end])
            }
        }
        try append(0, entryEnd)
        var offset = entryEnd
        for ext in projection.extensions {
            try check()
            let next = offset + 8 + ext.byteCount
            if ext.signature == undo { try append(offset, next) }
            offset = next
        }
        var hash = Insecure.SHA1()
        for offset in stride(from: 0, to: result.count, by: 65_536) {
            try check()
            hash.update(data: result[offset..<min(result.count, offset + 65_536)])
        }
        result.append(contentsOf: hash.finalize())
        try check()
        return result
    }

    /// Final candidate must have no derived caches and exactly the original
    /// REUC bytes. This is independent of the selected-entry delta check;
    /// neither alone is full mutation validation, freshness or authority.
    public static func validate(original: Data?, candidate: Data,
                                resolvedPath: Data? = nil,
                                originalEntries: [GitIndexValidation.Entry] = [],
                                check: () throws -> Void = {}) throws {
        try check()
        let before = try original.map { try GitIndexValidation.project($0, check: check).extensions } ?? []
        let after = try GitIndexValidation.project(candidate, check: check).extensions
        try admit(before, check: check)
        for ext in after {
            try check()
            guard ext.signature == undo else { throw Rejection.unsupported }
        }
        if resolvedPath == nil {
            guard after == before.filter({ $0.signature == undo }) else { throw Rejection.changed }
        } else {
            guard after.allSatisfy({ $0.signature == undo }), after.count == 1 else { throw Rejection.changed }
        }
        if let original, let oldRange = undoRange(byteCount: original.count, extensions: before),
           let newRange = undoRange(byteCount: candidate.count, extensions: after) {
            // Hash/size are early identity checks, not a substitute for retaining
            // the exact undo bytes. Compare in bounded cancellable chunks.
            for offset in stride(from: 0, to: oldRange.count, by: 65_536) {
                try check()
                let length = min(65_536, oldRange.count - offset)
                let oldStart = original.index(original.startIndex, offsetBy: oldRange.lowerBound + offset)
                let newStart = candidate.index(candidate.startIndex, offsetBy: newRange.lowerBound + offset)
                guard resolvedPath != nil || original[oldStart..<(oldStart + length)].elementsEqual(candidate[newStart..<(newStart + length)]) else {
                    throw Rejection.changed
                }
            }
        }
        if let resolvedPath {
            guard let newRange = undoRange(byteCount: candidate.count, extensions: after) else { throw Rejection.changed }
            let oldRecords = try original.flatMap { bytes -> [(Data, Data)]? in
                guard let range = undoRange(byteCount: bytes.count, extensions: before) else { return nil }
                return try parseUndo(Data(bytes[range]), check: check)
            } ?? []
            let newRecords = try parseUndo(Data(candidate[newRange]), check: check)
            let selected = originalEntries.filter { $0.rawPath == resolvedPath }
            guard !selected.isEmpty, selected.allSatisfy({ (1...3).contains($0.stage) }),
                  newRecords.filter({ $0.0 != resolvedPath }).elementsEqual(oldRecords.filter({ $0.0 != resolvedPath }),
                      by: { $0.0 == $1.0 && $0.1 == $1.1 }),
                  newRecords.filter({ $0.0 == resolvedPath }).map({ $0.1 }) == [undoRecord(path: resolvedPath, stages: selected)] else {
                throw Rejection.changed
            }
        }
        try check()
    }

    private static func undoRecord(path: Data, stages: [GitIndexValidation.Entry]) -> Data {
        var result = path + Data([0])
        for stage in 1...3 {
            let mode = stages.first { $0.stage == UInt8(stage) }?.mode ?? 0
            result.append(contentsOf: String(mode, radix: 8).utf8)
            result.append(0)
        }
        for stage in 1...3 { if let entry = stages.first(where: { $0.stage == UInt8(stage) }) { result.append(entry.objectID) } }
        return result
    }

    private static func parseUndo(_ bytes: Data, check: () throws -> Void) throws -> [(Data, Data)] {
        var records: [(Data, Data)] = []
        var offset = 0
        while offset < bytes.count {
            try check()
            let start = offset
            func field() throws -> Data {
                guard let end = bytes[offset...].firstIndex(of: 0) else { throw Rejection.changed }
                defer { offset = end + 1 }
                return Data(bytes[offset..<end])
            }
            let path = try field()
            guard !path.isEmpty, path.count <= GitIndexValidation.maximumPathBytes,
                  records.last.map({ $0.0.lexicographicallyPrecedes(path) }) ?? true else { throw Rejection.changed }
            var objectCount = 0
            for _ in 1...3 {
                let value = try field()
                guard !value.isEmpty, value.allSatisfy({ (48...55).contains($0) }),
                      let mode = UInt32(String(decoding: value, as: UTF8.self), radix: 8),
                      mode <= 0o177777 else { throw Rejection.changed }
                if mode != 0 { objectCount += 1 }
            }
            guard objectCount * 20 <= bytes.count - offset else { throw Rejection.changed }
            offset += objectCount * 20
            records.append((path, Data(bytes[start..<offset])))
        }
        return records
    }

    private static func undoRange(byteCount: Int, extensions: [GitIndexValidation.Extension]) -> Range<Int>? {
        var offset = byteCount - 20 - extensions.reduce(0) { $0 + 8 + $1.byteCount }
        for ext in extensions {
            let next = offset + 8 + ext.byteCount
            if ext.signature == undo { return (offset + 8)..<next }
            offset = next
        }
        return nil
    }

    private static func admit(_ extensions: [GitIndexValidation.Extension], check: () throws -> Void) throws {
        for ext in extensions {
            try check()
            guard ext.signature == undo || caches.contains(ext.signature) else { throw Rejection.unsupported }
        }
    }
}
