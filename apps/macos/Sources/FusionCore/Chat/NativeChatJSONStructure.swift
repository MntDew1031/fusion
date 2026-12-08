import Foundation

/// Shared strict JSON preflight for small security-sensitive local metadata.
/// JSONDecoder and JSONSerialization alone cannot report duplicate object keys.
public enum StrictLocalJSONDocument {
    public static func validate(_ data: Data) throws {
        var structure = NativeChatJSONStructure(data)
        try structure.validate()
    }
}

/// Bounded lexical pass that rejects duplicate JSON keys before JSONDecoder
/// can discard them. Value grammar remains JSONDecoder's responsibility.
struct NativeChatJSONStructure {
    private let bytes: [UInt8]
    private var index = 0
    private static let maximumDepth = 16

    init(_ data: Data) { bytes = Array(data) }

    mutating func validate() throws {
        try value(depth: 0)
        whitespace()
        guard index == bytes.count else { throw NativeChatLibraryError.corrupt }
    }

    private mutating func value(depth: Int) throws {
        whitespace()
        guard index < bytes.count else { throw NativeChatLibraryError.corrupt }
        switch bytes[index] {
        case 123, 91:
            guard depth < Self.maximumDepth else { throw NativeChatLibraryError.corrupt }
            if bytes[index] == 123 { try object(depth: depth + 1) }
            else { try array(depth: depth + 1) }
        case 34:
            _ = try string()
        default:
            let start = index
            while index < bytes.count && ![9, 10, 13, 32, 44, 93, 125].contains(bytes[index]) {
                index += 1
            }
            guard index > start else { throw NativeChatLibraryError.corrupt }
        }
    }

    private mutating func object(depth: Int) throws {
        index += 1
        whitespace()
        if consume(125) { return }
        var keys = Set<String>()
        while true {
            whitespace()
            let token = try string()
            guard let key = try JSONSerialization.jsonObject(
                with: Data(bytes[token]), options: .fragmentsAllowed
            ) as? String, keys.insert(key).inserted else {
                throw NativeChatLibraryError.corrupt
            }
            whitespace()
            guard consume(58) else { throw NativeChatLibraryError.corrupt }
            try value(depth: depth)
            whitespace()
            if consume(125) { return }
            guard consume(44) else { throw NativeChatLibraryError.corrupt }
        }
    }

    private mutating func array(depth: Int) throws {
        index += 1
        whitespace()
        if consume(93) { return }
        while true {
            try value(depth: depth)
            whitespace()
            if consume(93) { return }
            guard consume(44) else { throw NativeChatLibraryError.corrupt }
        }
    }

    private mutating func string() throws -> Range<Int> {
        let start = index
        guard consume(34) else { throw NativeChatLibraryError.corrupt }
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            if byte == 34 { return start..<index }
            guard byte >= 32 else { throw NativeChatLibraryError.corrupt }
            if byte == 92 {
                guard index < bytes.count else { throw NativeChatLibraryError.corrupt }
                index += 1
            }
        }
        throw NativeChatLibraryError.corrupt
    }

    private mutating func whitespace() {
        while index < bytes.count && [9, 10, 13, 32].contains(bytes[index]) { index += 1 }
    }

    private mutating func consume(_ byte: UInt8) -> Bool {
        guard index < bytes.count, bytes[index] == byte else { return false }
        index += 1
        return true
    }
}
