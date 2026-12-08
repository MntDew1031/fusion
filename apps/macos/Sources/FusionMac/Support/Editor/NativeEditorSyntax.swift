import AppKit
import SwiftUI

/// A bounded lexical preview, deliberately independent of the document model.
/// It is not a parser, diagnostics service, or language server.
enum NativeEditorLanguage: String, CaseIterable {
    case plain = "Plain Text", swift = "Swift", javascript = "JavaScript", typescript = "TypeScript"
    case json = "JSON", yaml = "YAML", python = "Python", shell = "Shell"
    static func filename(_ name: String) -> Self {
        switch (name as NSString).pathExtension.lowercased() {
        case "swift": .swift
        case "js", "jsx", "mjs", "cjs": .javascript
        case "ts", "tsx", "mts", "cts": .typescript
        case "json", "jsonc": .json
        case "yaml", "yml": .yaml
        case "py", "pyw": .python
        case "sh", "bash", "zsh": .shell
        default: [".zshrc", ".bashrc", ".bash_profile"].contains(name) ? .shell : .plain
        }
    }
}

struct NativeEditorSyntaxToken: Equatable {
    enum Kind: Equatable { case keyword, string, comment, number, key }
    let range: NSRange
    let kind: Kind
}

enum NativeEditorSyntax {
    static let maximumUTF16 = 32_768
    static let keywords: Set<String> = Set(("actor as async await associatedtype break case catch class const continue default defer deinit do else enum export extension false fileprivate final for from func function guard if import in init interface internal is let mutating namespace new nil nonisolated null open operator override package private protocol public raise repeat rethrows return self some static struct subscript super switch this throw throws true try typealias typeof undefined var void weak where while yield def del elif except finally lambda nonlocal pass with and or not None True False fi then done esac echo exit local function select until").split(separator: " ").map(String.init))
    static func tokens(_ text: NSString, language: NativeEditorLanguage) -> [NativeEditorSyntaxToken] {
        guard language != .plain else { return [] }
        let count = min(text.length, maximumUTF16)
        var result: [NativeEditorSyntaxToken] = [], i = 0
        let hashComments = [.python, .shell, .yaml].contains(language)
        func word(_ c: unichar) -> Bool { (65...90).contains(c) || (97...122).contains(c) || c == 95 || c == 36 }
        func digit(_ c: unichar) -> Bool { (48...57).contains(c) }
        func emit(_ start: Int, _ kind: NativeEditorSyntaxToken.Kind) { result.append(.init(range: NSRange(location: start, length: i - start), kind: kind)) }
        while i < count {
            let start = i, c = text.character(at: i)
            if (hashComments && c == 35) || (!hashComments && c == 47 && i + 1 < count && text.character(at: i + 1) == 47) {
                while i < count && ![10, 13].contains(text.character(at: i)) { i += 1 }; emit(start, .comment)
            } else if !hashComments && c == 47 && i + 1 < count && text.character(at: i + 1) == 42 {
                i += 2
                while i < count {
                    if i + 1 < count && text.character(at: i) == 42 && text.character(at: i + 1) == 47 { i += 2; break }
                    i += 1
                }; emit(start, .comment)
            } else if c == 34 || c == 39 || ((language == .javascript || language == .typescript || language == .shell) && c == 96) {
                i += 1
                while i < count {
                    let next = text.character(at: i); i += 1
                    if next == 92 { i = min(count, i + 1) } else if next == c { break }
                }
                var after = i
                while after < count && [9, 32].contains(text.character(at: after)) { after += 1 }
                emit(start, after < count && text.character(at: after) == 58 ? .key : .string)
            } else if digit(c) {
                i += 1
                while i < count && (digit(text.character(at: i)) || [46, 95].contains(text.character(at: i))) { i += 1 }
                emit(start, .number)
            } else if word(c) {
                i += 1
                while i < count && (word(text.character(at: i)) || digit(text.character(at: i))) { i += 1 }
                let value = text.substring(with: NSRange(location: start, length: i - start))
                var after = i
                while after < count && [9, 32].contains(text.character(at: after)) { after += 1 }
                if language == .yaml && after < count && text.character(at: after) == 58 { emit(start, .key) }
                else if keywords.contains(value) { emit(start, .keyword) }
            } else { i += 1 }
        }
        return result
    }
    @MainActor static func color(_ kind: NativeEditorSyntaxToken.Kind) -> NSColor {
        switch kind {
        // Retain dynamic colors so existing temporary runs adapt in-place.
        case .keyword: NSColor(Spectrum.info)
        case .string: NSColor(Spectrum.success)
        case .comment: NSColor(Spectrum.secondary)
        case .number: NSColor(Spectrum.body)
        case .key: NSColor(Spectrum.info)
        }
    }
}

/// UTF-16 offsets match AppKit; CRLF is one logical line. Edits rescan only
/// affected complete lines, then shift the untouched suffix by the edit delta.
struct NativeEditorLineIndex {
    private(set) var starts: [Int] = [0]
    private(set) var length = 0
    private var endings: [UInt8] = []
    private(set) var lineEndingName = "None"
    init(_ text: NSString) { rebuild(text) }
    mutating func rebuild(_ text: NSString) {
        length = text.length
        (starts, endings) = Self.scan(text, start: 0, end: text.length)
        updateEndingName()
    }
    func line(at offset: Int) -> Int {
        var low = 0, high = starts.count
        while low < high { let mid = (low + high) / 2; if starts[mid] <= offset { low = mid + 1 } else { high = mid } }
        return max(0, low - 1)
    }
    mutating func update(_ text: NSString, editedRange: NSRange, delta: Int) {
        let oldEnd = editedRange.location + editedRange.length - delta
        guard text.length - delta == length, editedRange.location >= 0, oldEnd >= editedRange.location,
              oldEnd <= length, editedRange.location <= length else { rebuild(text); return }
        let first = line(at: max(0, editedRange.location - 1))
        let last = min(starts.count - 1, line(at: min(length, oldEnd + 1)) + 1)
        let boundary = last == starts.count - 1 ? length : starts[last]
        let start = starts[first], newEnd = min(text.length, max(start, boundary + delta))
        let prefix = starts.prefix(first)
        let suffix = starts.filter { $0 > boundary }.map { $0 + delta }
        let scanned = Self.scan(text, start: start, end: newEnd)
        let remainingEndings = boundary == length ? [] : Array(endings.dropFirst(last))
        endings = Array(endings.prefix(first)) + scanned.1 + remainingEndings
        starts = Array(prefix) + scanned.0 + suffix
        length = text.length
        updateEndingName()
    }
    private mutating func updateEndingName() {
        let kinds = Set(endings)
        if kinds.count > 1 { lineEndingName = "Mixed" }
        else { lineEndingName = [1: "LF", 2: "CRLF", 3: "CR", 4: "NEL", 5: "LS", 6: "PS"][kinds.first ?? 0] ?? "None" }
    }
    private static func scan(_ text: NSString, start: Int, end: Int) -> ([Int], [UInt8]) {
        var result = [start], kinds: [UInt8] = [], i = start
        while i < end {
            let c = text.character(at: i); i += 1
            if c == 13 {
                if i < end && text.character(at: i) == 10 { i += 1; kinds.append(2) } else { kinds.append(3) }
                result.append(i)
            } else if c == 10 || c == 0x85 || c == 0x2028 || c == 0x2029 {
                result.append(i); kinds.append(c == 10 ? 1 : c == 0x85 ? 4 : c == 0x2028 ? 5 : 6)
            }
        }
        return (result, kinds)
    }
}
