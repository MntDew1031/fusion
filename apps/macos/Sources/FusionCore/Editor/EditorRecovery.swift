import Foundation

/// In-memory native Undo values and inert legacy presentation references. No editor persistence.
public enum EditorRecoveryError: String, Error, Equatable, Sendable {
    case invalid, historyMismatch
}

public enum EditorRecoverySlot: String, Codable, Equatable, Sendable { case a, b }
public enum EditorRecoveryAffinity: String, Codable, Equatable, Sendable { case upstream, downstream }
public enum EditorRecoveryAction: String, Codable, Equatable, Sendable { case edit, agentEdit }

public enum EditorRecoveryLimits {
    public static let maximumGroups = 32
    public static let maximumLogicalHistoryBytes = 8 * 1_024 * 1_024
    public static let bookkeepingBytes = 256
}

/// Exact ordered AppKit selection: a caret or the selected UTF-16 units.
/// AppKit's returned ranges are sorted, nonoverlapping and noncontiguous.
public struct EditorRecoverySelection: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let utf16Count: Int
    public let affinity: EditorRecoveryAffinity
    public let caret: Int?
    public let bitmap: Data?
    public var description: String { "EditorRecoverySelection([redacted])" }
    public var debugDescription: String { description }

    public init(utf16Count: Int, affinity: EditorRecoveryAffinity, caret: Int?, bitmap: Data?) throws {
        guard (0...EditorTextLimits.maximumFileBytes).contains(utf16Count) else { throw EditorRecoveryError.invalid }
        if let caret {
            guard bitmap == nil, (0...utf16Count).contains(caret) else { throw EditorRecoveryError.invalid }
        } else {
            guard let bitmap, utf16Count > 0, bitmap.count == (utf16Count + 7) / 8,
                  bitmap.contains(where: { $0 != 0 }) else { throw EditorRecoveryError.invalid }
            if utf16Count % 8 != 0 {
                let allowed = UInt8((1 << (utf16Count % 8)) - 1)
                guard bitmap.last! & ~allowed == 0 else { throw EditorRecoveryError.invalid }
            }
        }
        self.utf16Count = utf16Count; self.affinity = affinity; self.caret = caret
        self.bitmap = bitmap.map { $0.withUnsafeBytes { Data($0) } }
    }

    public static func capture(ranges: [Range<Int>], affinity: EditorRecoveryAffinity,
                               text: String) throws -> Self {
        let units = Array(text.utf16)
        guard units.count <= EditorTextLimits.maximumFileBytes, !ranges.isEmpty else { throw EditorRecoveryError.invalid }
        if ranges.count == 1, ranges[0].isEmpty {
            guard recoveryBoundary(ranges[0].lowerBound, units) else { throw EditorRecoveryError.invalid }
            return try Self(utf16Count: units.count, affinity: affinity, caret: ranges[0].lowerBound, bitmap: nil)
        }
        var bits = Data(repeating: 0, count: (units.count + 7) / 8)
        var previousEnd: Int?
        for range in ranges {
            guard !range.isEmpty, recoveryBoundary(range.lowerBound, units), recoveryBoundary(range.upperBound, units),
                  previousEnd.map({ $0 < range.lowerBound }) ?? true else { throw EditorRecoveryError.invalid }
            for offset in range { bits[offset / 8] |= UInt8(1 << (offset % 8)) }
            previousEnd = range.upperBound
        }
        return try Self(utf16Count: units.count, affinity: affinity, caret: nil, bitmap: bits)
    }

    public func ranges(in text: String) throws -> [Range<Int>] {
        let units = Array(text.utf16)
        guard units.count == utf16Count else { throw EditorRecoveryError.invalid }
        if let caret {
            guard recoveryBoundary(caret, units) else { throw EditorRecoveryError.invalid }
            return [caret..<caret]
        }
        guard let bitmap else { throw EditorRecoveryError.invalid }
        var result: [Range<Int>] = [], start: Int?
        for offset in 0...utf16Count {
            let selected = offset < utf16Count && bitmap[offset / 8] & UInt8(1 << (offset % 8)) != 0
            if selected, start == nil { start = offset }
            if !selected, let beginning = start {
                guard recoveryBoundary(beginning, units), recoveryBoundary(offset, units) else { throw EditorRecoveryError.invalid }
                result.append(beginning..<offset); start = nil
            }
        }
        return result
    }

    private enum CodingKeys: String, CodingKey { case utf16Count, affinity, caret, bitmap }
    public init(from decoder: Decoder) throws {
        try recoveryKeys(decoder, ["utf16Count", "affinity", "caret", "bitmap"])
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard c.contains(.caret), c.contains(.bitmap) else { throw EditorRecoveryError.invalid }
        try self.init(utf16Count: c.decode(Int.self, forKey: .utf16Count),
            affinity: c.decode(EditorRecoveryAffinity.self, forKey: .affinity),
            caret: c.decodeIfPresent(Int.self, forKey: .caret), bitmap: c.decodeIfPresent(Data.self, forKey: .bitmap))
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(utf16Count, forKey: .utf16Count); try c.encode(affinity, forKey: .affinity)
        try c.encode(caret, forKey: .caret); try c.encode(bitmap, forKey: .bitmap)
    }
}

public struct EditorRecoveryEdit: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let action: EditorRecoveryAction
    public let location: Int
    public let removedUTF8: Data
    public let insertedUTF8: Data
    public let beforeSelection: EditorRecoverySelection
    public let afterSelection: EditorRecoverySelection
    public var description: String { "EditorRecoveryEdit([redacted])" }
    public var debugDescription: String { description }
    public var logicalCharge: Int {
        2 * (beforeSelection.utf16Count + afterSelection.utf16Count) + EditorRecoveryLimits.bookkeepingBytes
    }

    public init(action: EditorRecoveryAction, location: Int, removedUTF8: Data, insertedUTF8: Data,
                beforeSelection: EditorRecoverySelection, afterSelection: EditorRecoverySelection) throws {
        guard (0...beforeSelection.utf16Count).contains(location), removedUTF8 != insertedUTF8 else {
            throw EditorRecoveryError.invalid
        }
        _ = try recoveryText(removedUTF8); _ = try recoveryText(insertedUTF8)
        self.action = action; self.location = location
        self.removedUTF8 = removedUTF8.withUnsafeBytes { Data($0) }
        self.insertedUTF8 = insertedUTF8.withUnsafeBytes { Data($0) }
        self.beforeSelection = beforeSelection; self.afterSelection = afterSelection
    }

    /// One exact scalar-aligned replacement represents the complete closed group.
    public static func capture(action: EditorRecoveryAction, before: String, after: String,
                               beforeSelection: EditorRecoverySelection,
                               afterSelection: EditorRecoverySelection) throws -> Self {
        _ = try beforeSelection.ranges(in: before); _ = try afterSelection.ranges(in: after)
        let lhs = Array(before.unicodeScalars), rhs = Array(after.unicodeScalars)
        var prefix = 0
        while prefix < min(lhs.count, rhs.count), lhs[prefix] == rhs[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < min(lhs.count, rhs.count) - prefix,
              lhs[lhs.count - suffix - 1] == rhs[rhs.count - suffix - 1] { suffix += 1 }
        func text(_ scalars: ArraySlice<Unicode.Scalar>) -> String { String(String.UnicodeScalarView(scalars)) }
        let location = text(lhs[..<prefix]).utf16.count
        return try Self(action: action, location: location,
            removedUTF8: Data(text(lhs[prefix..<(lhs.count - suffix)]).utf8),
            insertedUTF8: Data(text(rhs[prefix..<(rhs.count - suffix)]).utf8),
            beforeSelection: beforeSelection, afterSelection: afterSelection)
    }

    public func applying(to text: String, format: EditorTextFormat, forward: Bool) throws -> String {
        let removed = try recoveryText(forward ? removedUTF8 : insertedUTF8)
        let inserted = try recoveryText(forward ? insertedUTF8 : removedUTF8)
        let expected = forward ? beforeSelection : afterSelection
        let resulting = forward ? afterSelection : beforeSelection
        _ = try expected.ranges(in: text)
        let units = Array(text.utf16), length = removed.utf16.count
        guard location <= units.count, length <= units.count - location,
              recoveryBoundary(location, units), recoveryBoundary(location + length, units) else {
            throw EditorRecoveryError.historyMismatch
        }
        let native = text as NSString
        let range = NSRange(location: location, length: length)
        guard native.substring(with: range).utf8.elementsEqual(removed.utf8) else { throw EditorRecoveryError.historyMismatch }
        let next = native.replacingCharacters(in: range, with: inserted)
        _ = try EditorTextCodec.encode(next, format: format)
        _ = try resulting.ranges(in: next)
        return next
    }

    private enum CodingKeys: String, CodingKey { case action, location, removedUTF8, insertedUTF8, beforeSelection, afterSelection }
    public init(from decoder: Decoder) throws {
        try recoveryKeys(decoder, ["action", "location", "removedUTF8", "insertedUTF8", "beforeSelection", "afterSelection"])
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(action: c.decode(EditorRecoveryAction.self, forKey: .action), location: c.decode(Int.self, forKey: .location),
            removedUTF8: c.decode(Data.self, forKey: .removedUTF8), insertedUTF8: c.decode(Data.self, forKey: .insertedUTF8),
            beforeSelection: c.decode(EditorRecoverySelection.self, forKey: .beforeSelection),
            afterSelection: c.decode(EditorRecoverySelection.self, forKey: .afterSelection))
    }
}

public struct EditorRecoveryHistory: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let edits: [EditorRecoveryEdit]
    public let cursor: Int
    public let logicalCharge: Int
    public var description: String { "EditorRecoveryHistory([redacted])" }
    public var debugDescription: String { description }

    public init(edits: [EditorRecoveryEdit] = [], cursor: Int = 0, logicalCharge: Int = 0) throws {
        guard edits.count <= EditorRecoveryLimits.maximumGroups, (0...edits.count).contains(cursor),
              (0...EditorRecoveryLimits.maximumLogicalHistoryBytes).contains(logicalCharge),
              edits.reduce(0, { $0 + $1.logicalCharge }) <= logicalCharge else { throw EditorRecoveryError.invalid }
        self.edits = edits; self.cursor = cursor; self.logicalCharge = logicalCharge
    }

    @discardableResult public func validated(current: EditorTextSnapshot) throws -> Self {
        var text = current.text
        for edit in edits[..<cursor].reversed() { text = try edit.applying(to: text, format: current.format, forward: false) }
        for (index, edit) in edits.enumerated() {
            text = try edit.applying(to: text, format: current.format, forward: true)
            if index + 1 == cursor, !text.utf8.elementsEqual(current.text.utf8) { throw EditorRecoveryError.historyMismatch }
        }
        return self
    }

    private enum CodingKeys: String, CodingKey { case edits, cursor, logicalCharge }
    public init(from decoder: Decoder) throws {
        try recoveryKeys(decoder, ["edits", "cursor", "logicalCharge"])
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let edits: [EditorRecoveryEdit] = try recoveryArray(c, key: .edits, maximum: EditorRecoveryLimits.maximumGroups)
        try self.init(edits: edits, cursor: c.decode(Int.self, forKey: .cursor), logicalCharge: c.decode(Int.self, forKey: .logicalCharge))
    }
}

public struct WorkspaceEditorRecoveryReference: Codable, Equatable, Sendable {
    public let snapshotID: UUID
    public let revision: UInt64
    public let slot: EditorRecoverySlot
    public let sha256: String
    public let editorLayoutFingerprint: String
    public init(snapshotID: UUID, revision: UInt64, slot: EditorRecoverySlot, sha256: String, editorLayoutFingerprint: String) throws {
        func digest(_ value: String) -> Bool { value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }
        guard revision > 0, digest(sha256), digest(editorLayoutFingerprint) else { throw EditorRecoveryError.invalid }
        self.snapshotID = snapshotID; self.revision = revision; self.slot = slot; self.sha256 = sha256
        self.editorLayoutFingerprint = editorLayoutFingerprint
    }
    private enum CodingKeys: String, CodingKey { case snapshotID, revision, slot, sha256, editorLayoutFingerprint }
    public init(from decoder: Decoder) throws {
        try recoveryKeys(decoder, ["snapshotID", "revision", "slot", "sha256", "editorLayoutFingerprint"])
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(snapshotID: c.decode(UUID.self, forKey: .snapshotID), revision: c.decode(UInt64.self, forKey: .revision),
            slot: c.decode(EditorRecoverySlot.self, forKey: .slot), sha256: c.decode(String.self, forKey: .sha256),
            editorLayoutFingerprint: c.decode(String.self, forKey: .editorLayoutFingerprint))
    }
}

private func recoveryBoundary(_ offset: Int, _ units: [UInt16]) -> Bool {
    guard offset >= 0, offset <= units.count else { return false }
    return offset == 0 || offset == units.count || !(0xD800...0xDBFF).contains(units[offset - 1]) || !(0xDC00...0xDFFF).contains(units[offset])
}
private func recoveryText(_ bytes: Data) throws -> String {
    let owned = bytes.withUnsafeBytes { Data($0) }
    return try EditorTextCodec.decodeOwnedSubmittedBytes(owned, format: .utf8).text
}
private struct RecoveryKey: CodingKey {
    let stringValue: String
    let intValue: Int? = nil
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}
private func recoveryKeys(_ decoder: Decoder, _ keys: Set<String>) throws {
    let c = try decoder.container(keyedBy: RecoveryKey.self)
    guard Set(c.allKeys.map(\.stringValue)) == keys else { throw EditorRecoveryError.invalid }
}
private func recoveryArray<K: CodingKey, T: Decodable>(_ c: KeyedDecodingContainer<K>, key: K, maximum: Int) throws -> [T] {
    var values = try c.nestedUnkeyedContainer(forKey: key), result: [T] = []
    while !values.isAtEnd {
        guard result.count < maximum else { throw EditorRecoveryError.invalid }
        result.append(try values.decode(T.self))
    }
    return result
}
