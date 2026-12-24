import Foundation

/// The text of a SKILL.md file: a few named values between two "---" lines, then the instructions.
/// Only the name and the description are read. Everything else is listed in `ignoredKeys` and never acted on.
public struct NativeSkillDocument: Equatable, Sendable {
    private static let indentation = CharacterSet(charactersIn: " \t")
    private static let layoutWhitespace = CharacterSet(charactersIn: " \t\n\r")
    public var name = ""
    public var description = ""
    public var instructions = ""
    /// Other values in the file, such as "allowed-tools", in the order they appear.
    public var ignoredKeys: [String] = []

    public init(_ text: String) {
        var scalars = Substring(text).unicodeScalars
        if scalars.first == "\u{FEFF}" { scalars.removeFirst() }
        // Scalars, because Swift reads a Windows line ending as one character.
        let lines = scalars.split(separator: "\n", omittingEmptySubsequences: false)
        func isRule(_ line: Substring.UnicodeScalarView) -> Bool {
            line.starts(with: "---".unicodeScalars) && line.dropFirst(3).allSatisfy { $0 == " " || $0 == "\t" || $0 == "\r" }
        }
        guard let first = lines.first, isRule(first), let end = lines.dropFirst().firstIndex(where: isRule) else {
            instructions = String(scalars).trimmingCharacters(in: Self.layoutWhitespace)
            return
        }
        if end + 1 < lines.endIndex {
            instructions = String(scalars[lines[end + 1].startIndex...]).trimmingCharacters(in: Self.layoutWhitespace)
        }
        read(lines[1..<end].map { line in
            var text = String(line)
            if text.unicodeScalars.last == "\r" { text.unicodeScalars.removeLast() }
            return text
        })
    }

    private mutating func read(_ lines: [String]) {
        var values: [String: String] = [:]
        var index = 0
        while index < lines.count {
            let line = lines[index]
            index += 1
            guard let colon = line.firstIndex(of: ":"), line.first != " ", line.first != "\t", line.first != "#" else { continue }
            let key = String(line[..<colon])
            let rest = line[line.index(after: colon)...]
            guard key.range(of: #"\A[A-Za-z0-9_-]{1,64}\z"#, options: .regularExpression) != nil,
                  rest.isEmpty || rest.first == " " || rest.first == "\t" else { continue }
            // Lines that belong to this value are indented or empty.
            var more: [String] = []
            while index < lines.count, lines[index].isEmpty || lines[index].first == " " || lines[index].first == "\t" {
                more.append(lines[index]); index += 1
            }
            if key == "name" || key == "description" {
                if values[key] == nil { values[key] = Self.value(rest.trimmingCharacters(in: Self.indentation), more) }
            } else if !ignoredKeys.contains(key) { ignoredKeys.append(key) }
        }
        name = values["name"] ?? ""
        description = values["description"] ?? ""
    }

    private static func value(_ first: String, _ more: [String]) -> String {
        if first.isEmpty || first.hasPrefix("#") {
            // A comment can precede a scalar that starts on an indented line.
            guard let start = more.firstIndex(where: {
                let line = $0.trimmingCharacters(in: indentation)
                return !line.isEmpty && !line.hasPrefix("#")
            }) else { return "" }
            return value(more[start].trimmingCharacters(in: indentation), Array(more.dropFirst(start + 1)))
        }
        let trimmed = more.map { $0.trimmingCharacters(in: indentation) }
        let text: String
        switch first.first {
        case "|":
            let indent = more.first { !$0.trimmingCharacters(in: indentation).isEmpty }.map { $0.prefix { $0 == " " || $0 == "\t" }.count } ?? 0
            text = more.map { String($0.dropFirst(min(indent, $0.prefix { $0 == " " || $0 == "\t" }.count))) }.joined(separator: "\n")
        case ">": text = folded(trimmed)
        case "\"": return unquoted(folded([first] + trimmed))
        case "'": return singleQuoted(folded([first] + trimmed))
        default: text = plain([first] + trimmed)
        }
        return text.trimmingCharacters(in: layoutWhitespace)
    }

    private static func plain(_ lines: [String]) -> String {
        var content: [String] = []
        for line in lines {
            var separated = true
            var comment: String.Index?
            for index in line.unicodeScalars.indices {
                let character = line.unicodeScalars[index]
                if character == "#", separated { comment = index; break }
                separated = character == " " || character == "\t"
            }
            if let comment {
                content.append(line[..<comment].trimmingCharacters(in: indentation))
                break
            }
            content.append(line)
        }
        return folded(content)
    }

    private static func singleQuoted(_ text: String) -> String {
        var remaining = text.dropFirst(), result = ""
        while let character = remaining.popFirst() {
            if character == "'" {
                guard remaining.first == "'" else { break }
                remaining.removeFirst()
            }
            result.append(character)
        }
        return result
    }

    /// Lines of one paragraph become one line. An empty line stays a line break.
    private static func folded(_ lines: [String]) -> String {
        lines.reduce(into: "") { text, line in
            if line.isEmpty { text += "\n" }
            else { text += (text.isEmpty || text.hasSuffix("\n") ? "" : " ") + line }
        }
    }

    private static func unquoted(_ text: String) -> String {
        var units: [UInt16] = [], rest = Array(text.dropFirst().unicodeScalars)[...]
        while let next = rest.popFirst() {
            if next == "\"" { break }
            guard next == "\\" else { units += String(next).utf16; continue }
            guard let mark = rest.popFirst() else { break }
            func hex(_ count: Int) -> UInt32? {
                let digits = rest.prefix(count)
                guard digits.count == count, let number = UInt32(String(String.UnicodeScalarView(digits)), radix: 16) else { return nil }
                rest = rest.dropFirst(count)
                return number
            }
            switch mark {
            case "n": units.append(10)
            case "t": units.append(9)
            case "r": units.append(13)
            // Two \u values can be the halves of one character, so they are joined as UTF-16.
            case "u": if let number = hex(4) { units.append(UInt16(number)) }
            case "x": if let number = hex(2) { units.append(UInt16(number)) }
            case "b": units.append(8)
            case "f": units.append(12)
            case "U": if let scalar = hex(8).flatMap(Unicode.Scalar.init) { units += String(scalar).utf16 }
            default: units += String(mark).utf16
            }
        }
        return String(decoding: units, as: UTF16.self)
    }
}

/// Characters that can hide text or turn it around, shown as marks such as ⟦U+200B⟧.
public enum NativeSkillHiddenText {
    public static func isHidden(_ scalar: Unicode.Scalar) -> Bool {
        if scalar == "\n" || scalar == "\t" || scalar == " " { return false }
        if scalar.properties.isDefaultIgnorableCodePoint || scalar == "\u{2800}" { return true }
        return switch scalar.properties.generalCategory {
        case .control, .format, .privateUse, .surrogate, .unassigned, .lineSeparator, .paragraphSeparator, .spaceSeparator: true
        default: false
        }
    }

    public static func revealed(_ text: String) -> (text: String, count: Int) {
        var shown = String.UnicodeScalarView(), count = 0, scalars = Array(text.unicodeScalars)[...]
        while let scalar = scalars.popFirst() {
            if scalar == "\r", scalars.first == "\n" { continue }
            if isHidden(scalar) {
                count += 1
                shown.append(contentsOf: String(format: "⟦U+%04X⟧", scalar.value).unicodeScalars)
            } else { shown.append(scalar) }
        }
        return (String(shown), count)
    }
}
