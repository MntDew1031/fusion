import Foundation

/// Bounded lexical completion for the current in-memory buffer. This is not a
/// parser, type checker, language server, filesystem index, or model request.
enum NativeEditorCompletion {
    static let maximumScanUTF16 = 262_144
    static let maximumIdentifierUTF16 = 128
    static let maximumScannedIdentifiers = 8_192
    static let maximumResults = 64

    struct Result: Equatable {
        let range: NSRange
        let candidates: [String]
    }

    private struct Candidate {
        let value: String
        var occurrences: Int
        var nearestDistance: Int
        var isKeyword: Bool
    }

    static func suggestions(in text: NSString, selection: NSRange,
                            language: NativeEditorLanguage) -> Result? {
        guard selection.length == 0, selection.location != NSNotFound,
              selection.location >= 0, selection.location <= text.length,
              !splitsSurrogate(text, at: selection.location) else { return nil }
        let cursor = selection.location
        if cursor < text.length, isIdentifierContinuation(text.character(at: cursor)) { return nil }
        var prefixStart = cursor
        while prefixStart > 0, cursor - prefixStart < maximumIdentifierUTF16,
              isIdentifierContinuation(text.character(at: prefixStart - 1)) {
            prefixStart -= 1
        }
        guard prefixStart < cursor, isIdentifierStart(text.character(at: prefixStart)) else { return nil }
        if prefixStart > 0, isIdentifierContinuation(text.character(at: prefixStart - 1)) { return nil }
        let range = NSRange(location: prefixStart, length: cursor - prefixStart)
        let prefix = text.substring(with: range)

        var values = [String: Candidate]()
        var scanStart = max(0, cursor - maximumScanUTF16 / 2)
        let scanEnd = min(text.length, scanStart + maximumScanUTF16)
        scanStart = max(0, scanEnd - maximumScanUTF16)
        var offset = scanStart, scanned = 0
        if offset > 0, offset < scanEnd,
           isIdentifierContinuation(text.character(at: offset - 1)) {
            while offset < scanEnd, isIdentifierContinuation(text.character(at: offset)) { offset += 1 }
        }
        while offset < scanEnd {
            guard isIdentifierStart(text.character(at: offset)) else { offset += 1; continue }
            let start = offset
            offset += 1
            while offset < scanEnd, isIdentifierContinuation(text.character(at: offset)) { offset += 1 }
            let length = offset - start
            let hasInvalidLeadingContinuation = start > scanStart &&
                isIdentifierContinuation(text.character(at: start - 1))
            let truncatedAtRightBoundary = offset == scanEnd && scanEnd < text.length &&
                isIdentifierContinuation(text.character(at: scanEnd))
            guard !hasInvalidLeadingContinuation, !truncatedAtRightBoundary,
                  length <= maximumIdentifierUTF16,
                  scanned < maximumScannedIdentifiers else { continue }
            let value = text.substring(with: NSRange(location: start, length: length))
            if add(value, prefix: prefix, distance: abs(start - cursor), keyword: false, to: &values) {
                scanned += 1
            }
        }
        for keyword in keywords(for: language) {
            _ = add(keyword, prefix: prefix, distance: Int.max, keyword: true, to: &values)
        }
        let candidates = values.values.sorted { lhs, rhs in
            let lhsCase = lhs.value.hasPrefix(prefix) ? 0 : 1
            let rhsCase = rhs.value.hasPrefix(prefix) ? 0 : 1
            if lhsCase != rhsCase { return lhsCase < rhsCase }
            if lhs.occurrences != rhs.occurrences { return lhs.occurrences > rhs.occurrences }
            if lhs.nearestDistance != rhs.nearestDistance { return lhs.nearestDistance < rhs.nearestDistance }
            if lhs.isKeyword != rhs.isKeyword { return !lhs.isKeyword }
            return lhs.value < rhs.value
        }.prefix(maximumResults).map(\.value)
        guard !candidates.isEmpty else { return nil }
        return Result(range: range, candidates: candidates)
    }

    @discardableResult
    private static func add(_ value: String, prefix: String, distance: Int, keyword: Bool,
                            to values: inout [String: Candidate]) -> Bool {
        guard value != prefix, value.count > prefix.count,
              value.lowercased().hasPrefix(prefix.lowercased()) else { return false }
        if var candidate = values[value] {
            if !keyword { candidate.occurrences += 1 }
            candidate.nearestDistance = min(candidate.nearestDistance, distance)
            candidate.isKeyword = candidate.isKeyword && keyword
            values[value] = candidate
        } else {
            values[value] = Candidate(value: value, occurrences: keyword ? 0 : 1,
                                      nearestDistance: distance, isKeyword: keyword)
        }
        return true
    }

    private static func isIdentifierStart(_ value: unichar) -> Bool {
        (65...90).contains(value) || (97...122).contains(value) || value == 95 || value == 36
    }

    private static func isIdentifierContinuation(_ value: unichar) -> Bool {
        isIdentifierStart(value) || (48...57).contains(value)
    }

    private static func splitsSurrogate(_ text: NSString, at offset: Int) -> Bool {
        guard offset > 0, offset < text.length else { return false }
        return (0xD800...0xDBFF).contains(text.character(at: offset - 1)) &&
            (0xDC00...0xDFFF).contains(text.character(at: offset))
    }

    private static func keywords(for language: NativeEditorLanguage) -> [String] {
        switch language {
        case .plain: []
        case .swift: ("actor as async await associatedtype break case catch class continue default defer deinit do else enum extension false fileprivate final for func guard if import in init internal is let mutating nil nonisolated open operator override package private protocol public repeat rethrows return self some static struct subscript super switch throw throws true try typealias var weak where while").split(separator: " ").map(String.init)
        case .javascript: ("async await break case catch class const continue debugger default delete do else export extends false finally for function if import in instanceof let new null return static super switch this throw true try typeof undefined var void while with yield").split(separator: " ").map(String.init)
        case .typescript: ("abstract any as async await boolean break case catch class const continue declare default delete do else enum export extends false finally for from function if implements import in infer instanceof interface keyof let namespace never new null number object private protected public readonly return satisfies static string super switch symbol this throw true try type typeof undefined unknown var void while yield").split(separator: " ").map(String.init)
        case .json: ["false", "null", "true"]
        case .yaml: ["false", "null", "true"]
        case .python: ("False None True and as assert async await break case class continue def del elif else except finally for from global if import in is lambda match nonlocal not or pass raise return try while with yield").split(separator: " ").map(String.init)
        case .shell: ("case do done echo elif else esac exit export fi for function if in local select then until while").split(separator: " ").map(String.init)
        }
    }
}
