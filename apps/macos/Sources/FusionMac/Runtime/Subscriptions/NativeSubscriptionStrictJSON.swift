import Foundation

/// Validate original bytes BEFORE dictionary extraction or native argument decoding.
/// This does not replace the provider's exact envelope/type/ID schema decoder.
enum NativeSubscriptionStrictJSON {
    /// Exact top-level value slices after validating the entire original object.
    /// Data keys preserve decoded UTF-8 identity rather than String normalization.
    /// Only whitespace outside a value is omitted; values are never re-encoded.
    static func objectFields(_ data: Data, maximumBytes: Int = 4_194_304) throws -> [Data: Data] {
        try validate(data, maximumBytes: maximumBytes)
        var scanner = Scanner(bytes: Array(data))
        scanner.space()
        guard scanner.index < scanner.bytes.count, scanner.bytes[scanner.index] == 123 else {
            throw NativeSubscriptionToolError.invalidJSON
        }
        scanner.index += 1; scanner.space()
        if scanner.bytes[scanner.index] == 125 { return [:] }
        var fields: [Data: Data] = [:]
        while scanner.index < scanner.bytes.count {
            scanner.space()
            let key = try scanner.string()
            scanner.space()
            guard scanner.index < scanner.bytes.count, scanner.bytes[scanner.index] == 58 else {
                throw NativeSubscriptionToolError.invalidJSON
            }
            scanner.index += 1; scanner.space()
            let start = scanner.index
            try scanner.value(depth: 1)
            guard fields.updateValue(Data(scanner.bytes[start..<scanner.index]), forKey: key) == nil else {
                throw NativeSubscriptionToolError.invalidJSON
            }
            scanner.space()
            guard scanner.index < scanner.bytes.count else { throw NativeSubscriptionToolError.invalidJSON }
            if scanner.bytes[scanner.index] == 125 { return fields }
            guard scanner.bytes[scanner.index] == 44 else { throw NativeSubscriptionToolError.invalidJSON }
            scanner.index += 1
        }
        throw NativeSubscriptionToolError.invalidJSON
    }

    static func validate(_ data: Data, maximumBytes: Int = 4_194_304) throws {
        guard data.count <= maximumBytes else { throw NativeSubscriptionToolError.limit }
        guard String(data: data, encoding: .utf8) != nil else { throw NativeSubscriptionToolError.invalidJSON }
        var scanner = Scanner(bytes: Array(data))
        try scanner.value(depth: 0)
        scanner.space()
        guard scanner.index == scanner.bytes.count else { throw NativeSubscriptionToolError.invalidJSON }
    }
    private struct Scanner {
        let bytes: [UInt8]
        var index = 0
        var nodes = 0
        mutating func space() { while index < bytes.count && [9, 10, 13, 32].contains(bytes[index]) { index += 1 } }
        mutating func string() throws -> Data {
            guard index < bytes.count, bytes[index] == 34 else { throw NativeSubscriptionToolError.invalidJSON }
            let start = index
            index += 1
            while index < bytes.count {
                let byte = bytes[index]; index += 1
                if byte == 34 {
                    let text = try JSONDecoder().decode(String.self, from: Data(bytes[start..<index]))
                    return Data(text.utf8)
                }
                guard byte >= 32 else { throw NativeSubscriptionToolError.invalidJSON }
                if byte == 92 {
                    guard index < bytes.count else { throw NativeSubscriptionToolError.invalidJSON }
                    let escape = bytes[index]; index += 1
                    if escape == 117 {
                        let scalar = try hex()
                        if (0xD800...0xDBFF).contains(scalar) {
                            guard index + 1 < bytes.count, bytes[index] == 92, bytes[index + 1] == 117 else { throw NativeSubscriptionToolError.invalidJSON }
                            index += 2
                            guard (0xDC00...0xDFFF).contains(try hex()) else { throw NativeSubscriptionToolError.invalidJSON }
                        } else if (0xDC00...0xDFFF).contains(scalar) { throw NativeSubscriptionToolError.invalidJSON }
                    } else if ![34, 92, 47, 98, 102, 110, 114, 116].contains(escape) { throw NativeSubscriptionToolError.invalidJSON }
                }
            }
            throw NativeSubscriptionToolError.invalidJSON
        }
        mutating func hex() throws -> Int {
            guard index + 4 <= bytes.count else { throw NativeSubscriptionToolError.invalidJSON }
            var result = 0
            for _ in 0..<4 {
                let byte = bytes[index]; index += 1
                let digit: Int
                switch byte { case 48...57: digit = Int(byte - 48); case 65...70: digit = Int(byte - 55); case 97...102: digit = Int(byte - 87); default: throw NativeSubscriptionToolError.invalidJSON }
                result = result * 16 + digit
            }
            return result
        }
        mutating func value(depth: Int) throws {
            space(); nodes += 1
            guard depth <= 64, nodes <= 100_000, index < bytes.count else { throw NativeSubscriptionToolError.invalidJSON }
            let first = bytes[index]
            if first == 34 { _ = try string(); return }
            if first == 123 || first == 91 {
                let close: UInt8 = first == 123 ? 125 : 93
                index += 1; space()
                if index < bytes.count, bytes[index] == close { index += 1; return }
                var keys = Set<Data>()
                while index < bytes.count {
                    if first == 123 {
                        space(); let key = try string()
                        guard keys.insert(key).inserted else { throw NativeSubscriptionToolError.invalidJSON }
                        space(); guard index < bytes.count, bytes[index] == 58 else { throw NativeSubscriptionToolError.invalidJSON }; index += 1
                    }
                    try value(depth: depth + 1); space()
                    guard index < bytes.count else { throw NativeSubscriptionToolError.invalidJSON }
                    if bytes[index] == close { index += 1; return }
                    guard bytes[index] == 44 else { throw NativeSubscriptionToolError.invalidJSON }; index += 1
                }
                throw NativeSubscriptionToolError.invalidJSON
            }
            let start = index
            while index < bytes.count && ![9, 10, 13, 32, 44, 93, 125].contains(bytes[index]) { index += 1 }
            let token = Array(bytes[start..<index])
            if [Array("true".utf8), Array("false".utf8), Array("null".utf8)].contains(token) { return }
            guard !token.isEmpty else { throw NativeSubscriptionToolError.invalidJSON }
            var cursor = 0
            if token[cursor] == 45 { cursor += 1 }
            guard cursor < token.count else { throw NativeSubscriptionToolError.invalidJSON }
            if token[cursor] == 48 { cursor += 1 }
            else {
                guard (49...57).contains(token[cursor]) else { throw NativeSubscriptionToolError.invalidJSON }
                while cursor < token.count && (48...57).contains(token[cursor]) { cursor += 1 }
            }
            if cursor < token.count, token[cursor] == 46 {
                cursor += 1; let digits = cursor
                while cursor < token.count && (48...57).contains(token[cursor]) { cursor += 1 }
                guard cursor > digits else { throw NativeSubscriptionToolError.invalidJSON }
            }
            if cursor < token.count, [69, 101].contains(token[cursor]) {
                cursor += 1
                if cursor < token.count, [43, 45].contains(token[cursor]) { cursor += 1 }
                let digits = cursor
                while cursor < token.count && (48...57).contains(token[cursor]) { cursor += 1 }
                guard cursor > digits else { throw NativeSubscriptionToolError.invalidJSON }
            }
            guard cursor == token.count else { throw NativeSubscriptionToolError.invalidJSON }
        }
    }
}
