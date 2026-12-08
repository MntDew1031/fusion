import Foundation

/// Immutable coordinate conversion between AppKit's UTF-16 selections and
/// SourceKit's UTF-8 request offsets. It deliberately accepts scalar
/// boundaries inside a composed grapheme and preserves source bytes exactly.
struct NativeSourceTextCoordinates {
    static let maximumUTF8Bytes = 2 * 1024 * 1024
    static let maximumBatchSpans = 2_048

    let text: String
    let utf8Count: Int
    let utf16Count: Int

    init?(_ text: String) {
        let utf8Count = text.utf8.count
        guard utf8Count <= Self.maximumUTF8Bytes else { return nil }
        self.text = text
        self.utf8Count = utf8Count
        utf16Count = text.utf16.count
    }

    func utf8Offset(forUTF16Offset offset: Int) -> Int? {
        guard valid(offset, through: utf16Count) else { return nil }
        var utf8Offset = 0
        var utf16Offset = 0
        if offset == 0 { return 0 }
        for scalar in text.unicodeScalars {
            utf8Offset += utf8Length(of: scalar)
            utf16Offset += utf16Length(of: scalar)
            if offset == utf16Offset { return utf8Offset }
            if offset < utf16Offset { return nil }
        }
        return offset == utf16Offset ? utf8Offset : nil
    }

    func utf16Offset(forUTF8Offset offset: Int) -> Int? {
        guard valid(offset, through: utf8Count) else { return nil }
        var utf8Offset = 0
        var utf16Offset = 0
        if offset == 0 { return 0 }
        for scalar in text.unicodeScalars {
            utf8Offset += utf8Length(of: scalar)
            utf16Offset += utf16Length(of: scalar)
            if offset == utf8Offset { return utf16Offset }
            if offset < utf8Offset { return nil }
        }
        return offset == utf8Offset ? utf16Offset : nil
    }

    func utf16Range(forUTF8Offset offset: Int, length: Int) -> NSRange? {
        guard valid(offset, through: utf8Count),
              length != NSNotFound,
              length >= 0 else {
            return nil
        }
        let (end, overflow) = offset.addingReportingOverflow(length)
        guard !overflow,
              end <= utf8Count,
              let location = utf16Offset(forUTF8Offset: offset),
              let endLocation = utf16Offset(forUTF8Offset: end) else {
            return nil
        }
        return NSRange(location: location, length: endLocation - location)
    }

    /// Converts a bounded batch with one scalar walk. Input order, including
    /// duplicates, is preserved; any invalid endpoint rejects the whole batch.
    func utf16Ranges(forUTF8Spans spans: [(offset: Int, length: Int)]) -> [NSRange]? {
        guard spans.count <= Self.maximumBatchSpans else { return nil }
        guard !spans.isEmpty else { return [] }

        var endpoints: [Int] = []
        endpoints.reserveCapacity(spans.count * 2)
        for span in spans {
            guard valid(span.offset, through: utf8Count),
                  span.length != NSNotFound,
                  span.length >= 0 else {
                return nil
            }
            let (end, overflow) = span.offset.addingReportingOverflow(span.length)
            guard !overflow, end <= utf8Count else { return nil }
            endpoints.append(span.offset)
            endpoints.append(end)
        }
        endpoints.sort()
        var uniqueEndpoints: [Int] = []
        uniqueEndpoints.reserveCapacity(endpoints.count)
        for endpoint in endpoints where uniqueEndpoints.last != endpoint {
            uniqueEndpoints.append(endpoint)
        }

        var utf8Offset = 0
        var utf16Offset = 0
        var endpointIndex = 0
        var mapped: [Int: Int] = [:]
        mapped.reserveCapacity(uniqueEndpoints.count)
        while endpointIndex < uniqueEndpoints.count, uniqueEndpoints[endpointIndex] == 0 {
            mapped[0] = 0
            endpointIndex += 1
        }
        for scalar in text.unicodeScalars {
            utf8Offset += utf8Length(of: scalar)
            utf16Offset += utf16Length(of: scalar)
            while endpointIndex < uniqueEndpoints.count, uniqueEndpoints[endpointIndex] == utf8Offset {
                mapped[utf8Offset] = utf16Offset
                endpointIndex += 1
            }
            if endpointIndex < uniqueEndpoints.count, uniqueEndpoints[endpointIndex] < utf8Offset {
                return nil
            }
        }
        guard endpointIndex == uniqueEndpoints.count else { return nil }

        var ranges: [NSRange] = []
        ranges.reserveCapacity(spans.count)
        for span in spans {
            let end = span.offset + span.length // checked above
            guard let location = mapped[span.offset], let endLocation = mapped[end] else { return nil }
            ranges.append(NSRange(location: location, length: endLocation - location))
        }
        return ranges
    }

    private func valid(_ offset: Int, through count: Int) -> Bool {
        offset != NSNotFound && offset >= 0 && offset <= count
    }

    private func utf8Length(of scalar: Unicode.Scalar) -> Int {
        switch scalar.value {
        case 0..<0x80: return 1
        case 0..<0x800: return 2
        case 0..<0x1_0000: return 3
        default: return 4
        }
    }

    private func utf16Length(of scalar: Unicode.Scalar) -> Int {
        scalar.value < 0x1_0000 ? 1 : 2
    }
}
