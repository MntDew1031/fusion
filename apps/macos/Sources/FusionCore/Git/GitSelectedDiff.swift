import Foundation

public enum GitSelectedDiffSummary: Equatable, Sendable {
    case none
    case text(added: UInt64, deleted: UInt64)
    case binary
}

public enum GitSelectedDiffError: Error, Equatable, Sendable {
    case malformed, tooLarge
}

/// Canonical captured bytes and an inert display projection. Neither the text
/// nor its hunk markers are a parsed patch, navigation target or apply authority.
public struct GitSelectedDiffText: Equatable, Sendable {
    public let rawBytes: Data
    public let displayText: String
    /// Zero-based display lines whose raw bytes start with the ordinary unified
    /// marker "@@ ". These are display hints, not validated hunk instructions.
    public let hunkLineIndices: [Int]
}

public enum GitSelectedDiffClassification: Equatable, Sendable {
    case text(GitSelectedDiffText)
    case nonText
    case tooLarge
}

public enum GitSelectedDiff {
    public static let maximumSummaryBytes = 16 * 1_024
    public static let maximumRawBytes = 1_024 * 1_024
    public static let maximumDisplayBytes = 2 * 1_024 * 1_024
    public static let maximumDisplayLines = 20_000
    public static let maximumHunks = 2_000
    public static let tabColumns = 4

    /// Zero or one --numstat -z record with rename detection disabled. Only the
    /// first two TABs delimit fields; subsequent TAB/LF bytes belong to the path.
    /// The expected path is byte identity supplied by the caller, not authority.
    public static func parseNumstat(_ data: Data, expectedPath: Data) throws -> GitSelectedDiffSummary {
        guard data.count <= maximumSummaryBytes, expectedPath.count <= maximumSummaryBytes else {
            throw GitSelectedDiffError.tooLarge
        }
        guard !expectedPath.isEmpty, !expectedPath.contains(0) else { throw GitSelectedDiffError.malformed }
        if data.isEmpty { return .none }
        let bytes = [UInt8](data)
        guard bytes.last == 0, !bytes.dropLast().contains(0),
              let first = bytes.firstIndex(of: 9),
              let second = bytes[(first + 1)...].firstIndex(of: 9),
              Data(bytes[(second + 1)..<(bytes.count - 1)]) == expectedPath else {
            throw GitSelectedDiffError.malformed
        }
        let added = bytes[..<first], deleted = bytes[(first + 1)..<second]
        if added.elementsEqual([45]) && deleted.elementsEqual([45]) { return .binary }
        return try .text(added: decimal(added), deleted: decimal(deleted))
    }

    private static func decimal(_ bytes: ArraySlice<UInt8>) throws -> UInt64 {
        guard !bytes.isEmpty else { throw GitSelectedDiffError.malformed }
        var value: UInt64 = 0
        for byte in bytes {
            guard (48...57).contains(byte) else { throw GitSelectedDiffError.malformed }
            let (scaled, multiplyOverflow) = value.multipliedReportingOverflow(by: 10)
            let (next, addOverflow) = scaled.addingReportingOverflow(UInt64(byte - 48))
            guard !multiplyOverflow, !addOverflow else { throw GitSelectedDiffError.malformed }
            value = next
        }
        return value
    }

    /// LF preserves line boundaries; TAB expands to the next four-column stop.
    /// Columns count projected Unicode scalars, not proportional font/terminal
    /// cell widths. Empty text has one line; a final LF introduces an empty line.
    /// All controls/format scalars except LF/TAB are escaped, as are Unicode line
    /// separators and literal backslashes, so escaped controls remain visible.
    public static func classifyText(_ data: Data, isPatch: Bool) -> GitSelectedDiffClassification {
        guard data.count <= maximumRawBytes else { return .tooLarge }
        guard !data.contains(0) else { return .nonText }
        // The macOS 14 target lacks String(validating:as:). Round-trip equality
        // makes the older decoder strict while preserving an initial BOM.
        // Invalid UTF-8 can expand this bounded decode to at most 3 * raw cap;
        // it is rejected before building any display projection.
        let text = String(decoding: data, as: UTF8.self)
        guard text.utf8.elementsEqual(data) else { return .nonText }
        var display: [UInt8] = []
        display.reserveCapacity(data.count)
        var hunks: [Int] = []
        var line = 0, column = 0, rawPrefixPosition = 0
        var hunkPrefixMatches = true

        // Every append checks the encoded display bound first. No expanded
        // whole-file intermediate, array of scalar projections or partial public result.
        func append(_ bytes: some Collection<UInt8>) -> Bool {
            guard bytes.count <= maximumDisplayBytes - display.count else { return false }
            display.append(contentsOf: bytes)
            return true
        }

        for scalar in text.unicodeScalars {
            if scalar.value == 10 {
                guard line + 1 < maximumDisplayLines, append([10]) else { return .tooLarge }
                line += 1; column = 0; rawPrefixPosition = 0; hunkPrefixMatches = true
                continue
            }
            if isPatch && rawPrefixPosition < 3 {
                let expected: UInt32 = rawPrefixPosition < 2 ? 64 : 32
                hunkPrefixMatches = hunkPrefixMatches && scalar.value == expected
                rawPrefixPosition += 1
                if rawPrefixPosition == 3 && hunkPrefixMatches {
                    guard hunks.count < maximumHunks else { return .tooLarge }
                    hunks.append(line)
                }
            }
            if scalar.value == 9 {
                let width = tabColumns - column % tabColumns
                guard append(repeatElement(UInt8(32), count: width)) else { return .tooLarge }
                column += width
            } else if scalar.value == 92 {
                guard append([92, 92]) else { return .tooLarge }
                column += 2
            } else if CharacterSet.controlCharacters.contains(scalar)
                || CharacterSet.illegalCharacters.contains(scalar)
                || scalar.properties.generalCategory == .format
                || scalar.value == 0x2028 || scalar.value == 0x2029 {
                let escaped = "\\u{\(String(scalar.value, radix: 16).uppercased())}"
                guard append(escaped.utf8) else { return .tooLarge }
                column += escaped.utf8.count
            } else {
                if scalar.value < 128 {
                    guard append([UInt8(scalar.value)]) else { return .tooLarge }
                } else {
                    guard append(String(scalar).utf8) else { return .tooLarge }
                }
                column += 1
            }
        }
        return .text(.init(rawBytes: data, displayText: String(decoding: display, as: UTF8.self),
                           hunkLineIndices: hunks))
    }
}
