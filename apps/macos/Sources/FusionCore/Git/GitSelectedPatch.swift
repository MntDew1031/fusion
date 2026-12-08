import Foundation

/// A bounded, single-file ordinary unified patch. Parsed bytes are inert;
/// mutation still requires a fresh preview binding and the native write lease.
public struct GitSelectedPatch: Equatable, Sendable {
    public struct Hunk: Equatable, Sendable {
        public let ordinal: Int
        public let displayLine: Int
        public let patchBytes: Data
    }
    public let hunks: [Hunk]

    public static func parse(_ raw: Data, expectedPath: Data) throws -> Self {
        guard case .text = GitSelectedDiff.classifyText(raw, isPatch: true), raw.last == 10,
              !expectedPath.isEmpty, expectedPath.count <= 4096, !expectedPath.contains(0) else {
            throw GitSelectedDiffError.malformed
        }
        let lines = raw.split(separator: 10, omittingEmptySubsequences: false).dropLast().map(Data.init)
        guard lines.count >= 6, lines[0].starts(with: Data("diff --git ".utf8)),
              lines[2].starts(with: Data("--- ".utf8)), lines[3].starts(with: Data("+++ ".utf8)) else {
            throw GitSelectedDiffError.malformed
        }
        // Git terminates unquoted filenames containing spaces with a TAB.
        func name(_ line: Data) -> Data {
            let bytes = Data(line.dropFirst(4))
            return bytes.first != 34 && bytes.last == 9 ? Data(bytes.dropLast()) : bytes
        }
        let oldName = name(lines[2]), newName = name(lines[3])
        guard try path(oldName) == Data("a/".utf8) + expectedPath,
              try path(newName) == Data("b/".utf8) + expectedPath,
              lines[0] == Data("diff --git ".utf8) + oldName + Data([32]) + newName,
              String(decoding: lines[1], as: UTF8.self).range(of: "^index [0-9a-f]{4,40}\\.\\.[0-9a-f]{4,40} 100(644|755)$", options: .regularExpression) != nil else {
            throw GitSelectedDiffError.malformed
        }
        let header = lines.prefix(4).reduce(into: Data()) { $0.append($1); $0.append(10) }
        var hunks: [Hunk] = [], cursor = 4, oldEnd = 0, newEnd = 0
        while cursor < lines.count {
            guard hunks.count < GitSelectedDiff.maximumHunks else { throw GitSelectedDiffError.tooLarge }
            let start = cursor, range = try coordinates(lines[cursor])
            guard range.oldStart >= oldEnd, range.newStart >= newEnd else { throw GitSelectedDiffError.malformed }
            let (nextOld, oldOverflow) = range.oldStart.addingReportingOverflow(range.oldCount)
            let (nextNew, newOverflow) = range.newStart.addingReportingOverflow(range.newCount)
            guard !oldOverflow, !newOverflow else { throw GitSelectedDiffError.malformed }
            oldEnd = nextOld; newEnd = nextNew; cursor += 1
            var oldCount = 0, newCount = 0, changed = false, canMarkNoNewline = false
            while cursor < lines.count, !lines[cursor].starts(with: Data("@@ ".utf8)) {
                let line = lines[cursor]
                switch line.first {
                case 32: oldCount += 1; newCount += 1; canMarkNoNewline = true
                case 45: oldCount += 1; changed = true; canMarkNoNewline = true
                case 43: newCount += 1; changed = true; canMarkNoNewline = true
                case 92:
                    guard canMarkNoNewline, line == Data("\\ No newline at end of file".utf8) else { throw GitSelectedDiffError.malformed }
                    canMarkNoNewline = false
                default: throw GitSelectedDiffError.malformed
                }
                guard oldCount <= range.oldCount, newCount <= range.newCount else { throw GitSelectedDiffError.malformed }
                cursor += 1
            }
            guard changed, oldCount == range.oldCount, newCount == range.newCount else { throw GitSelectedDiffError.malformed }
            let body = lines[start..<cursor].reduce(into: Data()) { $0.append($1); $0.append(10) }
            hunks.append(Hunk(ordinal: hunks.count, displayLine: start, patchBytes: header + body))
        }
        guard !hunks.isEmpty else { throw GitSelectedDiffError.malformed }
        return Self(hunks: hunks)
    }

    private static func coordinates(_ bytes: Data) throws -> (oldStart: Int, oldCount: Int, newStart: Int, newCount: Int) {
        let text = String(decoding: bytes, as: UTF8.self)
        let expression = try NSRegularExpression(pattern: "^@@ -([0-9]+)(?:,([0-9]+))? \\+([0-9]+)(?:,([0-9]+))? @@(?: .*)?$")
        let full = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = expression.firstMatch(in: text, range: full), match.range == full else { throw GitSelectedDiffError.malformed }
        func number(_ index: Int, default fallback: Int? = nil) throws -> Int {
            let range = match.range(at: index)
            if range.location == NSNotFound, let fallback { return fallback }
            guard let swiftRange = Range(range, in: text), let value = Int(text[swiftRange]) else { throw GitSelectedDiffError.malformed }
            return value
        }
        let result = try (number(1), number(2, default: 1), number(3), number(4, default: 1))
        guard (result.0 > 0 || result.1 == 0), (result.2 > 0 || result.3 == 0) else { throw GitSelectedDiffError.malformed }
        return result
    }

    private static func path(_ bytes: Data) throws -> Data {
        guard bytes.first == 34 else { return bytes }
        guard bytes.count >= 2, bytes.last == 34 else { throw GitSelectedDiffError.malformed }
        let input = Array(bytes.dropFirst().dropLast()); var output = Data(), index = 0
        let escapes: [UInt8: UInt8] = [97: 7, 98: 8, 116: 9, 110: 10, 118: 11, 102: 12, 114: 13, 34: 34, 92: 92]
        while index < input.count {
            let byte = input[index]; index += 1
            if byte != 92 { output.append(byte); continue }
            guard index < input.count else { throw GitSelectedDiffError.malformed }
            let escaped = input[index]; index += 1
            if let value = escapes[escaped] { output.append(value) }
            else {
                guard (48...51).contains(escaped), index + 1 < input.count,
                      (48...55).contains(input[index]), (48...55).contains(input[index + 1]) else { throw GitSelectedDiffError.malformed }
                output.append((escaped - 48) * 64 + (input[index] - 48) * 8 + input[index + 1] - 48); index += 2
            }
        }
        return output
    }
}
