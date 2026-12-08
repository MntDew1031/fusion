import Foundation

/// Foundation JSON decoding accepts duplicate object keys. Reject them before
/// interpreting routing IDs, and cap nesting/node count before recursive decoding.
private struct NativeCodexJSONScanner {
    let bytes: [UInt8]
    var index = 0
    var nodes = 0
    mutating func skipSpace() { while index < bytes.count && [9, 10, 13, 32].contains(bytes[index]) { index += 1 } }
    mutating func string() throws -> String {
        guard index < bytes.count, bytes[index] == 34 else { throw NativeCodexTransportError.malformedFrame }
        let start = index; index += 1
        while index < bytes.count {
            let byte = bytes[index]; index += 1
            if byte == 92 { guard index < bytes.count else { break }; index += 1 }
            else if byte == 34 {
                guard let value = try? JSONSerialization.jsonObject(with: Data(bytes[start..<index]), options: [.fragmentsAllowed]) as? String
                else { throw NativeCodexTransportError.malformedFrame }
                return value
            }
        }
        throw NativeCodexTransportError.malformedFrame
    }
    mutating func value(depth: Int) throws {
        nodes += 1; skipSpace()
        guard depth <= 64, nodes <= 100_000, index < bytes.count else { throw NativeCodexTransportError.malformedFrame }
        let first = bytes[index]
        if first == 34 { _ = try string(); return }
        if first == 123 || first == 91 {
            let close: UInt8 = first == 123 ? 125 : 93
            index += 1; skipSpace()
            if index < bytes.count, bytes[index] == close { index += 1; return }
            var keys = Set<String>()
            while index < bytes.count {
                if first == 123 {
                    skipSpace(); let key = try string()
                    guard keys.insert(key).inserted else { throw NativeCodexTransportError.malformedFrame }
                    skipSpace(); guard index < bytes.count, bytes[index] == 58 else { throw NativeCodexTransportError.malformedFrame }
                    index += 1
                }
                try value(depth: depth + 1); skipSpace()
                guard index < bytes.count else { throw NativeCodexTransportError.malformedFrame }
                if bytes[index] == close { index += 1; return }
                guard bytes[index] == 44 else { throw NativeCodexTransportError.malformedFrame }
                index += 1
            }
            throw NativeCodexTransportError.malformedFrame
        }
        let start = index
        while index < bytes.count && ![9, 10, 13, 32, 44, 93, 125].contains(bytes[index]) { index += 1 }
        guard index > start else { throw NativeCodexTransportError.malformedFrame }
    }
}

enum NativeCodexJSONStructure {
    static func validate(_ data: Data) throws {
        guard data.count <= NativeCodexProtocol.maximumFrameBytes else { throw NativeCodexTransportError.oversizedFrame }
        var scanner = NativeCodexJSONScanner(bytes: Array(data))
        try scanner.value(depth: 0); scanner.skipSpace()
        guard scanner.index == scanner.bytes.count else { throw NativeCodexTransportError.malformedFrame }
    }
}
