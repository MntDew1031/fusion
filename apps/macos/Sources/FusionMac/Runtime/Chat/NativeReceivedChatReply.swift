import Foundation

/// The response boundary owns marker recognition and terminal whitespace. Only
/// the returned text can reach the transcript, checkpoints or linked clients.
struct NativeReceivedChatReply {
    static let maximumHandoffBytes = 8_192
    private static let opening = Array("<fusion-task-handoff>".unicodeScalars)
    private static let closing = Array("</fusion-task-handoff>".unicodeScalars)

    private struct FenceLine {
        var marker: Unicode.Scalar?
        var length = 0
        var hasTail = false
        var hasVisibleTail = false
        var hasBacktickInTail = false
        var isOrdinary = false

        mutating func accept(_ scalar: Unicode.Scalar) {
            if isOrdinary { return }
            if marker == nil {
                if scalar == " " || scalar == "\t" { return }
                guard scalar == "`" || scalar == "~" else { isOrdinary = true; return }
                marker = scalar
            }
            if !hasTail, marker == scalar { length += 1; return }
            hasTail = true
            if !NativeReceivedChatReply.isTrailingWhitespace(scalar) { hasVisibleTail = true }
            if scalar == "`" { hasBacktickInTail = true }
        }
    }

    private var fenceLine = FenceLine()
    private var fence: (marker: Unicode.Scalar, length: Int)?
    private var lookingForOpening = true
    private var openingPrefix = 0
    private var indent = ""
    private var insideHandoff = false
    private var closingPrefix = 0
    private var closingWhitespace = ""
    private var handoffOnOpeningLine = false
    private var handoffLineHasText = false
    private var inlineQuote: Unicode.Scalar?
    private var inlineBackticks = 0
    private var inlineCodeDelimiter = 0
    private var inlineEscaped = false
    private var previousInlineScalar: Unicode.Scalar?
    private var afterClosing = false
    private var closingIndent = ""
    private var whitespace = ""
    private var privateText = ""
    private var privateBytes = 0
    private(set) var rawFileReply = ""

    var handoff: String? {
        let text = privateText.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    mutating func append(_ chunk: String, retainingFileText: Bool = false,
                         retainingTrailingWhitespace: Bool = false) -> String {
        if retainingFileText { rawFileReply += chunk }
        // Large ordinary text chunks do not need to visit the marker and fence parser.
        if !insideHandoff, !afterClosing, !lookingForOpening, fenceLine.isOrdinary,
           !chunk.utf8.contains(UInt8(ascii: "\r")), !chunk.utf8.contains(UInt8(ascii: "\n")),
           let last = chunk.unicodeScalars.last, !Self.isTrailingWhitespace(last) {
            let result = whitespace + chunk
            whitespace = ""
            return result
        }

        var visible = ""
        for scalar in chunk.unicodeScalars {
            if insideHandoff {
                acceptPrivate(scalar)
                continue
            }
            if afterClosing {
                if scalar == "\r" || scalar == "\n" { closingIndent = ""; continue }
                if scalar == " " || scalar == "\t" { closingIndent.unicodeScalars.append(scalar); continue }
                afterClosing = false
                indent = closingIndent
                closingIndent = ""
            }
            if scalar == "\r" || scalar == "\n" {
                emitUnmatchedOpening(into: &visible)
                emit(scalar, into: &visible)
                finishLine()
                startLine()
                continue
            }
            fenceLine.accept(scalar)
            guard lookingForOpening else { emit(scalar, into: &visible); continue }
            if openingPrefix == 0, scalar == " " || scalar == "\t" {
                indent.unicodeScalars.append(scalar)
            } else if scalar == Self.opening[openingPrefix] {
                openingPrefix += 1
                if openingPrefix == Self.opening.count {
                    if !privateText.isEmpty { keepPrivate("\n"); keepPrivate("\n") }
                    insideHandoff = true
                    fenceLine = FenceLine()
                    handoffOnOpeningLine = true
                    handoffLineHasText = false
                    inlineQuote = nil
                    inlineBackticks = 0
                    inlineCodeDelimiter = 0
                    inlineEscaped = false
                    previousInlineScalar = nil
                    indent = ""
                    openingPrefix = 0
                }
            } else {
                lookingForOpening = false
                emitUnmatchedOpening(into: &visible)
                emit(scalar, into: &visible)
            }
        }
        if retainingTrailingWhitespace, !insideHandoff, !afterClosing, openingPrefix == 0 {
            visible += whitespace
            whitespace = ""
        }
        return visible
    }

    /// At an accepted completion, a partial opener can no longer start a block.
    func remainingVisibleText() -> String {
        guard !insideHandoff, openingPrefix > 0 else { return "" }
        var reply = self
        var visible = ""
        reply.emitUnmatchedOpening(into: &visible)
        return visible
    }

    // In a multiline note only an entire line can close the block.
    // Hold the candidate through its line ending so a quotation stays private.
    private mutating func acceptPrivate(_ scalar: Unicode.Scalar) {
        if scalar == "\r" || scalar == "\n" {
            if closingPrefix == Self.closing.count {
                finishHandoff()
            } else {
                keepUnmatchedClosing()
                keepPrivate(scalar)
                finishLine()
                startLine()
                handoffOnOpeningLine = false
                handoffLineHasText = false
            }
            return
        }
        let horizontalSpace = scalar == " " || scalar == "\t"
        fenceLine.accept(scalar)
        if handoffOnOpeningLine, scalar != "`" { finishInlineBackticks() }
        if closingPrefix == Self.closing.count {
            if horizontalSpace {
                if closingWhitespace.utf8.count < Self.maximumHandoffBytes {
                    closingWhitespace.unicodeScalars.append(scalar)
                }
                return
            }
            keepUnmatchedClosing()
        }
        let canStartClosing = handoffOnOpeningLine
            ? inlineQuote == nil && !inlineEscaped && inlineCodeDelimiter == 0
            : fence == nil && !handoffLineHasText
        if closingPrefix > 0 || canStartClosing {
            if scalar == Self.closing[closingPrefix] {
                closingPrefix += 1
                if handoffOnOpeningLine, closingPrefix == Self.closing.count { finishHandoff() }
                return
            }
            keepUnmatchedClosing()
            if canStartClosing, handoffOnOpeningLine, scalar == Self.closing[0] {
                closingPrefix = 1
                return
            }
        }
        if !horizontalSpace { handoffLineHasText = true }
        if handoffOnOpeningLine { observeInlineQuote(scalar) }
        keepPrivate(scalar)
    }

    private mutating func observeInlineQuote(_ scalar: Unicode.Scalar) {
        defer { previousInlineScalar = scalar }
        if scalar == "`", inlineQuote == nil, !inlineEscaped {
            inlineBackticks += 1
        } else if inlineCodeDelimiter != 0 {
            return
        } else if inlineEscaped {
            inlineEscaped = false
        } else if scalar == "\\" {
            inlineEscaped = true
        } else if let quote = inlineQuote {
            if scalar == quote { inlineQuote = nil }
        } else {
            switch scalar {
            case "\"": inlineQuote = scalar
            case "“": inlineQuote = "”"
            case "'", "‘":
                if previousInlineScalar.map(CharacterSet.alphanumerics.contains) != true {
                    inlineQuote = scalar == "‘" ? "’" : "'"
                }
            default: break
            }
        }
    }

    private mutating func finishInlineBackticks() {
        guard inlineBackticks > 0 else { return }
        if inlineCodeDelimiter == 0 {
            inlineCodeDelimiter = inlineBackticks
        } else if inlineCodeDelimiter == inlineBackticks {
            inlineCodeDelimiter = 0
        }
        inlineBackticks = 0
    }

    private mutating func keepUnmatchedClosing() {
        guard closingPrefix > 0 else { return }
        for part in Self.closing.prefix(closingPrefix) { keepPrivate(part) }
        for part in closingWhitespace.unicodeScalars { keepPrivate(part) }
        closingPrefix = 0
        closingWhitespace = ""
        handoffLineHasText = true
    }

    private mutating func finishHandoff() {
        closingPrefix = 0
        closingWhitespace = ""
        insideHandoff = false
        afterClosing = true
        startLine()
    }

    func handoff(adding secondary: Self) -> String? {
        guard let other = secondary.handoff else { return handoff }
        guard handoff != nil else { return other }
        var combined = self
        for scalar in ("\n\n" + other).unicodeScalars { combined.keepPrivate(scalar) }
        return combined.handoff
    }

    private mutating func keepPrivate(_ scalar: Unicode.Scalar) {
        let bytes = scalar.utf8.count
        if privateBytes + bytes <= Self.maximumHandoffBytes {
            privateText.unicodeScalars.append(scalar)
            privateBytes += bytes
        }
    }

    private mutating func emitUnmatchedOpening(into visible: inout String) {
        whitespace += indent
        indent = ""
        for scalar in Self.opening.prefix(openingPrefix) { emit(scalar, into: &visible) }
        openingPrefix = 0
    }

    private mutating func emit(_ scalar: Unicode.Scalar, into visible: inout String) {
        if Self.isTrailingWhitespace(scalar) {
            whitespace.unicodeScalars.append(scalar)
        } else {
            if !whitespace.isEmpty {
                visible += whitespace
                whitespace = ""
            }
            visible.unicodeScalars.append(scalar)
        }
    }

    private mutating func startLine() {
        fenceLine = FenceLine()
        lookingForOpening = fence == nil
    }

    private mutating func finishLine() {
        guard let marker = fenceLine.marker, fenceLine.length >= 3 else { return }
        if let open = fence {
            if marker == open.marker, fenceLine.length >= open.length, !fenceLine.hasVisibleTail { fence = nil }
        } else if marker == "~" || !fenceLine.hasBacktickInTail {
            fence = (marker, fenceLine.length)
        }
    }

    // Match the end trimming in the Web assistant-text rule.
    private static func isTrailingWhitespace(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0009...0x000D, 0x0020, 0x00A0, 0x1680, 0x2000...0x200A,
             0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF: true
        default: false
        }
    }
}
