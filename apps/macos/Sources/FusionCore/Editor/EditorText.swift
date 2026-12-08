import Foundation

/// Per-value ceilings, not a process memory budget or filesystem read authority.
public enum EditorTextLimits {
    public static let maximumFileBytes = 1_048_576
}

public enum EditorTextFormat: String, Codable, Equatable, Sendable {
    case utf8, utf8WithBOM
}

/// Constant errors never include source paths or text.
public enum EditorTextError: String, Error, Equatable, Sendable {
    case byteLimit, unsupportedEncoding, invalidUTF8, binaryContent, revisionExhausted
}

/// Validated supplied bytes only. This is neither a disk read nor proof of save.
public struct EditorTextSnapshot: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let bytes: Data
    public let text: String
    public let format: EditorTextFormat
    public var description: String { "EditorTextSnapshot([redacted])" }
    public var debugDescription: String { description }

    fileprivate init(bytes: Data, text: String, format: EditorTextFormat) {
        self.bytes = bytes; self.text = text; self.format = format
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.bytes == rhs.bytes }
}

public enum EditorTextCodec {
    private static let utf8BOM = Data([0xEF, 0xBB, 0xBF])

    public static func decode(_ bytes: Data) throws -> EditorTextSnapshot {
        guard bytes.count <= EditorTextLimits.maximumFileBytes else { throw EditorTextError.byteLimit }
        // Own the buffer even when the caller supplied a mutable Foundation alias.
        let owned = bytes.withUnsafeBytes { Data($0) }
        if owned.starts(with: [0xFF, 0xFE]) || owned.starts(with: [0xFE, 0xFF]) ||
           owned.starts(with: [0x00, 0x00, 0xFE, 0xFF]) {
            throw EditorTextError.unsupportedEncoding
        }
        // NUL is deliberately unsupported; this is not universal binary detection.
        guard !owned.contains(0) else { throw EditorTextError.binaryContent }
        let hasBOM = owned.starts(with: utf8BOM)
        let body = hasBOM ? Data(owned.dropFirst(utf8BOM.count)) : owned
        let text = try decodeScalars(body)
        return EditorTextSnapshot(bytes: owned, text: text, format: hasBOM ? .utf8WithBOM : .utf8)
    }

    /// Validate an immutable, already-owned submission without another payload
    /// copy. The package caller must supply Swift Data with owned storage and
    /// copy-on-write isolation: no borrowed buffers or mutable Foundation aliases.
    /// Unlike public decode, this trusted ownership boundary does not establish
    /// ownership for arbitrary supplied Data, and format is never inferred.
    package static func decodeOwnedSubmittedBytes(_ ownedBytes: Data, format: EditorTextFormat) throws -> EditorTextSnapshot {
        guard ownedBytes.count <= EditorTextLimits.maximumFileBytes else { throw EditorTextError.byteLimit }
        if ownedBytes.starts(with: [0xFF, 0xFE]) || ownedBytes.starts(with: [0xFE, 0xFF]) ||
           ownedBytes.starts(with: [0x00, 0x00, 0xFE, 0xFF]) {
            throw EditorTextError.unsupportedEncoding
        }
        guard !ownedBytes.contains(0) else { throw EditorTextError.binaryContent }
        let prefixCount: Int
        switch format {
        case .utf8:
            prefixCount = 0 // Every leading FEFF belongs to the submitted text.
        case .utf8WithBOM:
            guard ownedBytes.starts(with: utf8BOM) else { throw EditorTextError.unsupportedEncoding }
            prefixCount = utf8BOM.count
        }
        let text = try ownedBytes.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            try decodeScalars(bytes.dropFirst(prefixCount))
        }
        return EditorTextSnapshot(bytes: ownedBytes, text: text, format: format)
    }

    private static func decodeScalars<Bytes: Collection>(_ bytes: Bytes) throws -> String where Bytes.Element == UInt8 {
        // Foundation's data initializer strips a leading BOM. That would erase
        // the second BOM after our format prefix was removed. Swift's scalar
        // decoder preserves FEFF and rejects malformed input without repair.
        // Unlike String(validating:as:), this API also supports macOS 14.
        var input = bytes.makeIterator()
        var decoder = Unicode.UTF8()
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(bytes.count)
        while true {
            switch decoder.decode(&input) {
            case .scalarValue(let scalar): scalars.append(scalar)
            case .emptyInput: return String(scalars)
            case .error: throw EditorTextError.invalidUTF8
            }
        }
    }

    public static func encode(_ text: String, format: EditorTextFormat) throws -> Data {
        let prefix = format == .utf8WithBOM ? utf8BOM : Data()
        guard text.utf8.count <= EditorTextLimits.maximumFileBytes - prefix.count else { throw EditorTextError.byteLimit }
        guard !text.unicodeScalars.contains(where: { $0.value == 0 }) else { throw EditorTextError.binaryContent }
        // No newline, Unicode normalization, trimming or format conversion.
        var bytes = prefix
        bytes.append(contentsOf: text.utf8)
        return bytes
    }
}
