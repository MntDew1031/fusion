import Foundation

/// A leading think block or one unambiguous closing tag separates reasoning.
/// Embedded examples and code markers remain literal answer text.
public struct NativeChatReasoningContent: Equatable, Sendable {
    public let answer: String
    public let reasoning: String?

    public init(_ text: String, reasoning: String? = nil, isStreaming: Bool = false,
                canContainUntaggedReasoning: Bool = false) {
        let leading = text.prefix { $0.isWhitespace }
        let body = text.dropFirst(leading.count)
        guard body.hasPrefix("<think>"), !Self.insideCode(text[..<body.startIndex]) else {
            if reasoning?.isEmpty != false, !body.contains("<think>"),
               let closing = body.range(of: "</think>"),
               !body[closing.upperBound...].contains("</think>"),
               !Self.insideCode(text[..<closing.lowerBound]) {
                self.answer = String(body[closing.upperBound...])
                let extracted = String(leading) + String(body[..<closing.lowerBound])
                self.reasoning = extracted.isEmpty ? nil : extracted
                return
            }
            // A split opening delimiter must not flash as answer text. Final
            // malformed output still uses the exact original bytes.
            let holdOpening = isStreaming && !body.isEmpty && "<think>".hasPrefix(body)
            let holdUntagged = isStreaming && canContainUntaggedReasoning && reasoning?.isEmpty != false && !body.isEmpty
            self.answer = holdOpening || holdUntagged ? "" : text
            self.reasoning = reasoning?.isEmpty == false ? reasoning : nil
            return
        }
        let thought = body.dropFirst("<think>".count)
        let closing = thought.range(of: "</think>")
        let extracted = String(leading) + String(closing.map { thought[..<$0.lowerBound] } ?? thought)
        self.answer = closing.map { String(thought[$0.upperBound...]) } ?? ""
        let combined = (reasoning ?? "") + extracted
        self.reasoning = combined.isEmpty ? nil : combined
    }

    private static func insideCode(_ prefix: Substring) -> Bool {
        var fenceMarker: Character?
        var fenceLength = 0
        var inlineLength = 0
        var atLineIndent = true
        var indent = 0
        var index = prefix.startIndex
        while index < prefix.endIndex {
            let marker = prefix[index]
            guard marker == "`" || marker == "~" else {
                if marker.isNewline {
                    atLineIndent = true
                    indent = 0
                } else if atLineIndent && marker == " " {
                    indent += 1
                } else if atLineIndent && marker == "\t" {
                    indent += 4
                } else {
                    atLineIndent = false
                }
                index = prefix.index(after: index)
                continue
            }
            var end = prefix.index(after: index)
            while end < prefix.endIndex && prefix[end] == marker { end = prefix.index(after: end) }
            let length = prefix.distance(from: index, to: end)
            let atFenceIndent = atLineIndent && indent < 4
            if let activeFence = fenceMarker {
                if atFenceIndent && marker == activeFence && length >= fenceLength,
                   prefix[end...].drop(while: { $0 == " " || $0 == "\t" }).first?.isNewline == true {
                    fenceMarker = nil
                    fenceLength = 0
                }
            } else if inlineLength > 0 {
                if marker == "`" && length == inlineLength { inlineLength = 0 }
            } else if atFenceIndent && length >= 3 {
                fenceMarker = marker
                fenceLength = length
            } else if indent < 4 && marker == "`" {
                inlineLength = length
            }
            atLineIndent = false
            index = end
        }
        return fenceMarker != nil || inlineLength > 0 || indent >= 4
    }
}
