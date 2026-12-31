import Foundation
import FusionCore

/// A deliberately small Markdown surface for model output. Parsing produces
/// display values only. Web links require an explicit click; project links are
/// opt-in internal intents intercepted by the host. Code remains inert text.
struct ChatMarkdownDocument: Equatable {
    struct Source: Equatable, Sendable {
        let number: Int
        let title: String
        let destination: URL

        init(number: Int = 0, title: String, destination: URL) {
            self.number = number
            self.title = title
            self.destination = destination
        }

        init(title: String, url: URL) {
            self.init(title: title, destination: url)
        }
    }

    struct ListItem: Equatable {
        let marker: String
        let content: AttributedString
        let indentation: Int
        let taskComplete: Bool?
    }

    struct Table: Equatable {
        enum Alignment: Equatable {
            case leading
            case center
            case trailing
        }

        let headers: [AttributedString]
        let alignments: [Alignment]
        let rows: [[AttributedString]]
    }

    struct BlockQuote: Equatable {
        struct Line: Equatable {
            let depth: Int
            let content: AttributedString
        }

        let lines: [Line]

        var visibleText: String {
            lines.map { String($0.content.characters) }.joined(separator: "\n")
        }

        var maximumDepth: Int {
            lines.map(\.depth).max() ?? 1
        }

        let accessibilityLabel = "Quoted text"
    }

    enum Block: Equatable {
        case heading(level: Int, content: AttributedString)
        case paragraph(AttributedString)
        case list(items: [ListItem])
        case blockQuote(BlockQuote)
        case table(Table)
        case code(language: String?, content: String)
        case inertToolCall(String)
        case plain(String)

        var visibleText: String {
            switch self {
            case .heading(_, let content), .paragraph(let content):
                String(content.characters)
            case .list(let items):
                items.map { item in
                    String(repeating: " ", count: item.indentation) + "\(item.marker) \(String(item.content.characters))"
                }.joined(separator: "\n")
            case .blockQuote(let quote):
                quote.visibleText
            case .table(let table):
                ([table.headers] + table.rows)
                    .map { $0.map { String($0.characters) }.joined(separator: " | ") }
                    .joined(separator: "\n")
            case .code(_, let content), .inertToolCall(let content), .plain(let content):
                content
            }
        }
    }

    let blocks: [Block]
    var sources: [Source] = []
    var codePaths: [Int: String] = [:]

    var visibleText: String {
        blocks.map(\.visibleText).joined(separator: "\n")
    }
}

enum ChatStreamingTail {
    case literal(String)
    case code(before: String, source: String)
    case table(ChatMarkdownDocument, remainder: String)
}

enum ChatMarkdownParser {
    /// Which links a message may carry. `ravenReply` is for text a synced Raven model wrote, which an
    /// attached file can steer: pictures become their description and mail links join web links.
    enum Links { case web, projectFiles, ravenReply }

    static let textualToolWarning = "This looked like a tool call, so Fusion didn't run it."
    private static let referenceDefinition = try! NSRegularExpression(
        pattern: #"^[ \t]{0,3}\[([^\]\r\n]{1,120})\]:[ \t]*(\S+)[ \t]*$"#)
    private static let referenceUse = try! NSRegularExpression(
        pattern: #"\[([^\]\r\n]{1,120})\]\[([^\]\r\n]{1,120})\]"#)
    private static let image = try! NSRegularExpression(
        pattern: #"!\[([^\]\r\n]*)\]\(([^)\r\n]+)\)"#)
    static let maximumStreamingBytes = 64 * 1_024
    private static let maximumBlockQuoteDepth = 8
    private static let maximumBlockQuoteLines = 256
    private static let maximumTableColumns = 32
    private static let maximumTableBodyRows = 256

    private struct FenceOpening {
        let length: Int
        let language: String?

        /// At least as many backticks as the opening, so a longer fence can hold shorter ones.
        func isClosed(by line: String) -> Bool {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return trimmed.count >= length && trimmed.allSatisfy { $0 == "`" }
        }
    }

    private struct TableRow {
        let cells: [String]
        let containsUnescapedPipe: Bool
    }

    private static func isLineBreak(_ character: Character) -> Bool {
        // CRLF is a single Swift Character; other Unicode separators remain content.
        character == "\n" || character == "\r\n" || character == "\r"
    }

    /// A completed creator draft is reviewable text even when the rest of the reply is paged.
    /// Only inspect bounded replies and honor enclosing fences so examples stay literal.
    static func skillDraft(in source: String) -> (text: String, remainder: String)? {
        guard source.utf8.count <= 256 * 1_024, source.contains(NativeSkill.draftLanguage) else { return nil }
        let lines = source.split(omittingEmptySubsequences: false, whereSeparator: isLineBreak)
        var open: (index: Int, fence: FenceOpening)?
        for (index, line) in lines.enumerated() {
            if let current = open {
                guard current.fence.isClosed(by: String(line)) else { continue }
                if current.fence.language == NativeSkill.draftLanguage, index > current.index + 1 {
                    let text = source[lines[current.index + 1].startIndex..<lines[index - 1].endIndex]
                    let remainder = source[..<lines[current.index].startIndex] + source[line.endIndex...]
                    return (String(text), remainder.trimmingCharacters(in: .whitespacesAndNewlines))
                }
                open = nil
            } else if let fence = fenceOpening(String(line)) {
                open = (index, fence)
            }
        }
        return nil
    }

    /// Only complete block boundaries are promoted to Markdown while tokens
    /// are still arriving. The remainder stays literal until it is settled.
    static func stableStreamingPrefix(_ source: String) -> Substring {
        var lineStart = source.startIndex
        var stableEnd = lineStart
        var openFence: FenceOpening?
        while let newline = source[lineStart...].firstIndex(where: isLineBreak) {
            let line = String(source[lineStart..<newline])
            let next = source.index(after: newline)
            if let fence = openFence {
                if fence.isClosed(by: line) {
                    openFence = nil
                    stableEnd = next
                }
            } else if let opening = fenceOpening(line) {
                openFence = opening
            } else if line.trimmingCharacters(in: .whitespaces).isEmpty ||
                        (line.contains("]:") && referenceDefinition.firstMatch(
                            in: line, range: NSRange(line.startIndex..<line.endIndex, in: line)
                        ) != nil) {
                stableEnd = next
            }
            lineStart = next
        }
        return source[..<stableEnd]
    }

    static func provisionalStreamingTail(_ source: String) -> ChatStreamingTail {
        var lineStart = source.startIndex
        var openFence: (start: String.Index, fence: FenceOpening)?
        while let newline = source[lineStart...].firstIndex(where: isLineBreak) {
            let line = String(source[lineStart..<newline])
            if let open = openFence {
                if open.fence.isClosed(by: line) { openFence = nil }
            } else if let opening = fenceOpening(line) {
                openFence = (lineStart, opening)
            }
            lineStart = source.index(after: newline)
        }
        if let start = openFence?.start {
            return .code(before: String(source[..<start]), source: String(source[start...]))
        }
        if source.contains("|"), let newline = source.lastIndex(where: isLineBreak) {
            let sourceLines = source[...newline].split(omittingEmptySubsequences: false, whereSeparator: isLineBreak)
            let lines = sourceLines.map(String.init)
            var tableEnd: Int?
            for index in lines.indices {
                if let table = table(at: index, lines: lines, links: .web) {
                    tableEnd = table.nextIndex
                }
            }
            if let tableEnd {
                let end = sourceLines[tableEnd].startIndex
                return .table(parse(String(source[..<end])), remainder: String(source[end...]))
            }
        }
        return .literal(source)
    }

    static func parse(_ rawSource: String, allowProjectFileLinks: Bool = false) -> ChatMarkdownDocument {
        parse(rawSource, links: allowProjectFileLinks ? .projectFiles : .web)
    }

    static func parse(_ rawSource: String, links: Links) -> ChatMarkdownDocument {
        let prepared = prepareReferences(rawSource, links: links)
        let source = prepared.body
        let sourceLines = source.split(omittingEmptySubsequences: false, whereSeparator: isLineBreak)
        let lines = sourceLines.map(String.init)
        var blocks: [ChatMarkdownDocument.Block] = []
        var codePaths: [Int: String] = [:]
        var index = 0

        while index < lines.count {
            if lines[index].trimmingCharacters(in: .whitespaces).isEmpty {
                index += 1
                continue
            }

            if let opening = fenceOpening(lines[index]) {
                guard let closing = ((index + 1)..<lines.count).first(where: { opening.isClosed(by: lines[$0]) }) else {
                    // An unterminated fence is malformed Markdown. Preserve it
                    // verbatim instead of hiding delimiters or inventing code.
                    let content = String(source[sourceLines[index].startIndex...])
                    blocks.append(isLikelyTextualToolCall(content) ? .inertToolCall(content) : .plain(content))
                    break
                }
                let content = closing > index + 1 ?
                    String(source[sourceLines[index + 1].startIndex..<sourceLines[closing - 1].endIndex]) : ""
                let (language, path) = ChatReviewedCodeBlock.fence(opening.language)
                if language != NativeSkill.draftLanguage, let path = path ?? ChatReviewedCodeBlock.precedingPath(index > 0 ? lines[index - 1] : nil) {
                    codePaths[blocks.count] = path
                }
                blocks.append(.code(language: language, content: content))
                index = closing + 1
                continue
            }

            if let parsedQuote = blockQuote(at: index, lines: lines, links: links) {
                if case .plain = parsedQuote.block {
                    let content = String(source[sourceLines[index].startIndex..<sourceLines[parsedQuote.nextIndex - 1].endIndex])
                    blocks.append(isLikelyTextualToolCall(content) ? .inertToolCall(content) : .plain(content))
                } else {
                    blocks.append(parsedQuote.block)
                }
                index = parsedQuote.nextIndex
                continue
            }

            if let parsedTable = table(at: index, lines: lines, links: links) {
                let content = String(source[sourceLines[index].startIndex..<sourceLines[parsedTable.nextIndex - 1].endIndex])
                blocks.append(isLikelyTextualToolCall(content) ? .inertToolCall(content) : .table(parsedTable.table))
                index = parsedTable.nextIndex
                continue
            }

            if let heading = heading(lines[index]) {
                blocks.append(isLikelyTextualToolCall(heading.content) ? .inertToolCall(lines[index]) :
                    .heading(level: heading.level, content: inline(heading.content, links: links)))
                index += 1
                continue
            }

            if listItem(lines[index]) != nil {
                let start = index
                var items: [ChatMarkdownDocument.ListItem] = []
                while index < lines.count, let item = listItem(lines[index]) {
                    items.append(.init(marker: item.marker, content: inline(item.content, links: links),
                                       indentation: item.indentation, taskComplete: item.taskComplete))
                    index += 1
                }
                let content = String(source[sourceLines[start].startIndex..<sourceLines[index - 1].endIndex])
                blocks.append(isLikelyTextualToolCall(content) ? .inertToolCall(content) : .list(items: items))
                continue
            }

            var paragraph: [String] = []
            if tableHeader(at: index, lines: lines) != nil {
                // Table parsing already rejected this candidate's body. Start
                // its paragraph fallback with the header so the remaining
                // source lines stay in the same visible block.
                paragraph.append(lines[index])
                index += 1
            }
            while index < lines.count,
                  !lines[index].trimmingCharacters(in: .whitespaces).isEmpty,
                  fenceOpening(lines[index]) == nil,
                  !isBlockQuoteCandidate(lines[index]),
                  tableHeader(at: index, lines: lines) == nil,
                  heading(lines[index]) == nil,
                  listItem(lines[index]) == nil {
                paragraph.append(lines[index])
                index += 1
            }
            if !paragraph.isEmpty {
                let content = paragraph.joined(separator: "\n")
                blocks.append(isLikelyTextualToolCall(content) ? .inertToolCall(content) :
                    .paragraph(inline(content, links: links)))
            }
        }

        return ChatMarkdownDocument(blocks: blocks, sources: prepared.sources, codePaths: codePaths)
    }

    static func isLikelyTextualToolCall(_ source: String) -> Bool {
        let lower = source.lowercased()
        if lower.contains("<tool_call") || lower.contains("<function_call") ||
            lower.contains("tool_call:") || lower.contains("function_call:") { return true }
        return lower.contains("\"name\"") && lower.contains("\"arguments\"") &&
            (lower.contains("{") || lower.contains("["))
    }

    static func completedStreamingLinks(in source: String) -> AttributedString {
        let hasInlineStyle = source.contains("**") || source.contains("`")
        guard hasInlineStyle || source.contains("](") else { return AttributedString(source) }
        let display = hasInlineStyle ? closingInline(source, settlesLinks: false) : source
        let parsed = inline(display, links: .web, onlyExplicitLinks: true)
        return hasInlineStyle || parsed.runs.contains(where: { $0.link != nil }) ? parsed : AttributedString(source)
    }

    private static func prepareReferences(_ source: String, links: Links) -> (body: String, sources: [ChatMarkdownDocument.Source]) {
        guard source.contains("][") && source.contains("]:") else { return (source, []) }
        let lines = source.components(separatedBy: .newlines)
        var definitions: [String: URL] = [:]
        var body: [String] = []
        var openFence: FenceOpening?
        for line in lines {
            if let fence = openFence {
                body.append(line)
                if fence.isClosed(by: line) { openFence = nil }
                continue
            }
            if let opening = fenceOpening(line) { openFence = opening; body.append(line); continue }
            let range = NSRange(line.startIndex..<line.endIndex, in: line)
            if let match = referenceDefinition.firstMatch(in: line, range: range),
               let idRange = Range(match.range(at: 1), in: line),
               let urlRange = Range(match.range(at: 2), in: line),
               let url = URL(string: String(line[urlRange])), isAllowedWebLink(url) {
                definitions[String(line[idRange]).lowercased()] = url
            } else {
                body.append(line)
            }
        }
        guard !definitions.isEmpty else { return (source, []) }
        var rendered: [String] = []
        var sources: [ChatMarkdownDocument.Source] = []
        var describedImage = false
        openFence = nil
        for line in body {
            if let fence = openFence {
                rendered.append(line)
                if fence.isClosed(by: line) { openFence = nil }
                continue
            }
            if let opening = fenceOpening(line) { openFence = opening; rendered.append(line); continue }
            var rewritten = line
            let matches = referenceUse.matches(in: line, range: NSRange(line.startIndex..<line.endIndex, in: line))
            for match in matches {
                guard let titleRange = Range(match.range(at: 1), in: line),
                      let idRange = Range(match.range(at: 2), in: line),
                      let destination = definitions[String(line[idRange]).lowercased()] else { continue }
                let title = String(line[titleRange])
                if links == .ravenReply, isImage(titleRange, in: line) { describedImage = true; continue }
                if !sources.contains(where: { $0.destination == destination }) {
                    sources.append(.init(number: sources.count + 1, title: title, destination: destination))
                }
            }
            for match in matches.reversed() {
                guard let fullRange = Range(match.range, in: rewritten),
                      let titleRange = Range(match.range(at: 1), in: line),
                      let idRange = Range(match.range(at: 2), in: line),
                      let destination = definitions[String(line[idRange]).lowercased()] else { continue }
                rewritten.replaceSubrange(fullRange, with: "[\(line[titleRange])](\(destination.absoluteString))")
            }
            rendered.append(rewritten)
        }
        return sources.isEmpty && !describedImage ? (source, []) : (rendered.joined(separator: "\n"), sources)
    }

    /// `titleRange` starts just inside the opening bracket.
    private static func isImage(_ titleRange: Range<String.Index>, in line: String) -> Bool {
        let bracket = line.index(before: titleRange.lowerBound)
        return bracket > line.startIndex && line[line.index(before: bracket)] == "!"
    }

    private static func blockQuote(
        at index: Int,
        lines: [String],
        links: Links
    ) -> (block: ChatMarkdownDocument.Block, nextIndex: Int)? {
        guard isBlockQuoteCandidate(lines[index]) else { return nil }

        var nextIndex = index
        while nextIndex < lines.count, isBlockQuoteCandidate(lines[nextIndex]) {
            nextIndex += 1
        }

        let source = lines[index..<nextIndex].joined(separator: "\n")
        guard nextIndex - index <= maximumBlockQuoteLines else {
            return (.plain(source), nextIndex)
        }

        var quoteLines: [ChatMarkdownDocument.BlockQuote.Line] = []
        quoteLines.reserveCapacity(nextIndex - index)
        for line in lines[index..<nextIndex] {
            guard let parsed = blockQuoteLine(line), parsed.depth <= maximumBlockQuoteDepth else {
                // Do not partially render a quote whose nesting exceeds the
                // supported surface. Its original Markdown remains visible.
                return (.plain(source), nextIndex)
            }
            quoteLines.append(.init(depth: parsed.depth, content: inline(parsed.content, links: links)))
        }
        return (.blockQuote(.init(lines: quoteLines)), nextIndex)
    }

    private static func isBlockQuoteCandidate(_ line: String) -> Bool {
        let spaces = line.prefix(while: { $0 == " " }).count
        guard spaces <= 3 else { return false }
        return line.dropFirst(spaces).first == ">"
    }

    private static func blockQuoteLine(_ line: String) -> (depth: Int, content: String)? {
        let spaces = line.prefix(while: { $0 == " " }).count
        guard spaces <= 3 else { return nil }

        var remainder = line.dropFirst(spaces)
        var depth = 0
        while remainder.first == ">" {
            depth += 1
            remainder = remainder.dropFirst()
            if remainder.first == " " {
                remainder = remainder.dropFirst()
            }
        }
        guard depth > 0 else { return nil }
        return (depth, String(remainder))
    }

    private static func table(
        at index: Int,
        lines: [String],
        links: Links
    ) -> (table: ChatMarkdownDocument.Table, nextIndex: Int)? {
        guard let header = tableHeader(at: index, lines: lines) else { return nil }

        let columnCount = header.row.cells.count
        var rows: [[AttributedString]] = []
        var nextIndex = index + 2
        while nextIndex < lines.count,
              !lines[nextIndex].trimmingCharacters(in: .whitespaces).isEmpty,
              let body = tableRow(lines[nextIndex]),
              body.containsUnescapedPipe,
              fenceOpening(lines[nextIndex]) == nil,
              heading(lines[nextIndex]) == nil,
              listItem(lines[nextIndex]) == nil {
            guard body.cells.count <= columnCount else {
                // A Markdown renderer must not discard overflow cells. Keep
                // the entire candidate as ordinary text instead.
                return nil
            }
            guard rows.count < maximumTableBodyRows else {
                // Do not present part of an oversized table.
                return nil
            }
            let padded = body.cells + Array(repeating: "", count: columnCount - body.cells.count)
            rows.append(padded.map { inline($0, links: links) })
            nextIndex += 1
        }

        return (
            .init(
                headers: header.row.cells.map { inline($0, links: links) },
                alignments: header.alignments,
                rows: rows
            ),
            nextIndex
        )
    }

    private static func tableHeader(
        at index: Int,
        lines: [String]
    ) -> (row: TableRow, alignments: [ChatMarkdownDocument.Table.Alignment])? {
        guard index + 1 < lines.count,
              let header = tableRow(lines[index]),
              let delimiter = tableRow(lines[index + 1]),
              header.containsUnescapedPipe,
              delimiter.containsUnescapedPipe,
              !header.cells.isEmpty,
              header.cells.count == delimiter.cells.count,
              header.cells.count <= maximumTableColumns else {
            return nil
        }
        let parsedAlignments = delimiter.cells.map(tableAlignment)
        guard !parsedAlignments.contains(where: { $0 == nil }) else { return nil }
        return (header, parsedAlignments.compactMap { $0 })
    }

    private static func tableRow(_ line: String) -> TableRow? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }

        var cells: [String] = []
        var cell = ""
        var escaping = false
        var lastCharacterWasDelimiter = false
        var containsUnescapedPipe = false

        for character in trimmed {
            if escaping {
                if character == "|" {
                    cell.append("|")
                } else {
                    cell.append("\\")
                    cell.append(character)
                }
                escaping = false
                lastCharacterWasDelimiter = false
            } else if character == "\\" {
                escaping = true
                lastCharacterWasDelimiter = false
            } else if character == "|" {
                cells.append(cell)
                cell = ""
                containsUnescapedPipe = true
                lastCharacterWasDelimiter = true
            } else {
                cell.append(character)
                lastCharacterWasDelimiter = false
            }
        }
        if escaping {
            cell.append("\\")
        }
        cells.append(cell)

        if trimmed.first == "|" {
            cells.removeFirst()
        }
        if lastCharacterWasDelimiter {
            cells.removeLast()
        }
        return .init(
            cells: cells.map { $0.trimmingCharacters(in: .whitespaces) },
            containsUnescapedPipe: containsUnescapedPipe
        )
    }

    private static func tableAlignment(_ value: String) -> ChatMarkdownDocument.Table.Alignment? {
        let marker = value.trimmingCharacters(in: .whitespaces)
        let characters = Array(marker)
        guard !characters.isEmpty else { return nil }

        var lower = 0
        var upper = characters.count
        let hasLeadingColon = characters[lower] == ":"
        if hasLeadingColon { lower += 1 }
        let hasTrailingColon = lower < upper && characters[upper - 1] == ":"
        if hasTrailingColon { upper -= 1 }

        guard upper - lower >= 3,
              characters[lower..<upper].allSatisfy({ $0 == "-" }) else {
            return nil
        }
        switch (hasLeadingColon, hasTrailingColon) {
        case (true, true): return .center
        case (false, true): return .trailing
        default: return .leading
        }
    }

    private static func inline(
        _ source: String, links: Links, onlyExplicitLinks: Bool = false
    ) -> AttributedString {
        let source = links == .ravenReply ? withoutDirectionControls(source) : source
        let safeSource = links != .ravenReply && source.contains("![") ? image.stringByReplacingMatches(in: source,
            range: NSRange(source.startIndex..<source.endIndex, in: source), withTemplate: "[$1]($2)") : source
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible,
            // Preserve boundaries between adjacent links to the same URL.
            appliesSourcePositionAttributes: safeSource.contains("](")
        )
        guard var result = try? AttributedString(markdown: safeSource, options: options) else {
            return AttributedString(safeSource)
        }
        if links == .ravenReply { describeImages(&result) }

        // Text only follows a link after an explicit click. Restrict even that
        // path to credential-free web URLs or opt-in project-relative intents.
        // Absolute paths and model-supplied custom schemes remain inert.
        let found = result.runs.compactMap { run -> (Range<AttributedString.Index>, URL?)? in
            guard let link = run.link else { return nil }
            if onlyExplicitLinks {
                // Foundation can autolink a still-incomplete Markdown destination.
                guard let position = run.markdownSourcePosition, let label = Range(position, in: safeSource),
                      safeSource[label.upperBound...].hasPrefix("](") else {
                    return (run.range, nil)
                }
            }
            return (run.range, link)
        }
        for (range, link) in found {
            if let link, links == .ravenReply ? isAllowedRavenLink(link) : isAllowedWebLink(link) { continue }
            result[range].link = links == .projectFiles ? link.flatMap { ChatFileReference.parse($0)?.internalURL } : nil
        }
        return result
    }

    /// Leaves only a picture's description. Its address is dropped, so nothing can load it.
    private static func describeImages(_ text: inout AttributedString) {
        let images = text.runs.filter { $0.imageURL != nil }.map(\.range)
        for range in images.reversed() {
            let isBlank = text[range].characters.allSatisfy { $0 == "\u{FFFC}" || $0.isWhitespace }
            text[range].imageURL = nil
            if isBlank { text.characters.replaceSubrange(range, with: "Image") }
        }
    }

    /// Characters that reorder text could disguise the address shown after a link.
    private static func withoutDirectionControls(_ source: String) -> String {
        guard source.unicodeScalars.contains(where: isDirectionControl) else { return source }
        return String(String.UnicodeScalarView(source.unicodeScalars.filter { !isDirectionControl($0) }))
    }

    private static func isDirectionControl(_ scalar: Unicode.Scalar) -> Bool {
        (0x202A...0x202E).contains(scalar.value) || (0x2066...0x2069).contains(scalar.value)
    }

    static func isAllowedRavenLink(_ link: URL) -> Bool {
        if link.scheme?.lowercased() == "mailto" { return mailAddress(link) != nil }
        guard isAllowedWebLink(link), let host = link.host(percentEncoded: false), isPlain(host),
              !host.contains(where: \.isWhitespace) else { return false }
        return link.port.map { (1...65_535).contains($0) } ?? true
    }

    /// The readable address of a mail link. One that is not valid UTF-8 has none, so it stays plain text.
    static func mailAddress(_ link: URL) -> String? {
        guard link.scheme?.lowercased() == "mailto" else { return nil }
        let raw = link.absoluteString.dropFirst("mailto:".count).prefix { $0 != "?" && $0 != "#" }
        guard let address = String(raw).removingPercentEncoding?.trimmingCharacters(in: .whitespacesAndNewlines),
              address.contains("@"), !address.contains("%"), isPlain(address) else { return nil }
        return address
    }

    private static func isPlain(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: false
            default: true
            }
        }
    }

    static func isAllowedWebLink(_ link: URL) -> Bool {
        guard let components = URLComponents(url: link, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil else { return false }
        return true
    }

    private static func fenceOpening(_ line: String) -> FenceOpening? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let length = trimmed.prefix(while: { $0 == "`" }).count
        guard length >= 3 else { return nil }
        let remainder = trimmed.dropFirst(length)
        guard !remainder.contains("`") else { return nil }
        let language = remainder.trimmingCharacters(in: .whitespaces)
        return FenceOpening(length: length, language: language.isEmpty ? nil : language)
    }

    private static func heading(_ line: String) -> (level: Int, content: String)? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let level = trimmed.prefix(while: { $0 == "#" }).count
        guard (1...6).contains(level), trimmed.dropFirst(level).first == " " else { return nil }
        return (level, String(trimmed.dropFirst(level + 1)))
    }

    private static func listItem(_ line: String)
        -> (marker: String, content: String, indentation: Int, taskComplete: Bool?)? {
        let indentation = min(24, line.prefix(while: { $0 == " " || $0 == "\t" }).reduce(0) { column, character in
            character == "\t" ? (column / 4 + 1) * 4 : column + 1
        })
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if let first = trimmed.first, ["-", "*", "+"].contains(first) {
            let remainder = trimmed.dropFirst()
            guard remainder.first == " " else { return nil }
            let content = remainder.dropFirst()
            switch content.prefix(4).lowercased() {
            case "[x] ": return ("☑", String(content.dropFirst(4)), indentation, true)
            case "[ ] ": return ("☐", String(content.dropFirst(4)), indentation, false)
            default: return ("•", String(content), indentation, nil)
            }
        }

        let digits = trimmed.prefix(while: { $0.isNumber })
        guard !digits.isEmpty else { return nil }
        let suffix = trimmed.dropFirst(digits.count)
        guard let punctuation = suffix.first, punctuation == "." || punctuation == ")",
              suffix.dropFirst().first == " " else { return nil }
        return ("\(digits)\(punctuation)", String(suffix.dropFirst(2)), indentation, nil)
    }

    // MARK: Raven replies still arriving

    /// Hides or completes the unfinished end of a reply, so markers do not show and then vanish.
    static func settledStreamingTail(_ text: String) -> String {
        var lines = text.split(omittingEmptySubsequences: false, whereSeparator: isLineBreak).map(String.init)
        var openFence: FenceOpening?
        var start = 0
        for (index, line) in lines.enumerated() {
            if let fence = openFence {
                if fence.isClosed(by: line) { openFence = nil; start = index + 1 }
            } else if let opening = fenceOpening(line) {
                openFence = opening
            } else if line.trimmingCharacters(in: .whitespaces).isEmpty {
                start = index + 1
            }
        }
        if let fence = openFence {
            // A closing fence that is still arriving is not code.
            if let last = lines.last?.trimmingCharacters(in: .whitespaces), !last.isEmpty, last.count < fence.length,
               last.allSatisfy({ $0 == "`" }) { lines.removeLast() }
            return (lines + [String(repeating: "`", count: fence.length)]).joined(separator: "\n")
        }
        if let last = lines.last, start < lines.count,
           last.range(of: #"^\s*(?:[-=*+>#|`~:\s]|\d+[.)]?)+$"#, options: .regularExpression) != nil,
           last.range(of: #"^\s*\|.*\|\s*$"#, options: .regularExpression) == nil {
            lines.removeLast()
        }
        guard start < lines.count else { return lines.joined(separator: "\n") }
        // A table is only a table once its second line is complete.
        if lines[start].trimmingCharacters(in: .whitespaces).hasPrefix("|"), lines.count - start < 3 {
            return lines[..<start].joined(separator: "\n")
        }
        let tail = closingInline(lines[start...].joined(separator: "\n"))
        return (lines[..<start] + [tail]).joined(separator: "\n")
    }

    private static func closingInline(_ text: String, settlesLinks: Bool = true) -> String {
        var characters = Array(text)
        var open: [(marker: String, at: Int)] = []
        var bracket: Int?
        var index = 0
        func run(_ character: Character, at index: Int) -> Int {
            var end = index
            while end < characters.count, characters[end] == character { end += 1 }
            return end - index
        }
        while index < characters.count {
            let character = characters[index]
            switch character {
            case "\\":
                index += 2
                continue
            case "`":
                let length = run("`", at: index)
                var cursor = index + length, closed = false
                while cursor < characters.count {
                    if characters[cursor] == "`" {
                        let next = run("`", at: cursor)
                        cursor += next
                        if next == length { closed = true; break }
                    } else { cursor += 1 }
                }
                if closed { index = cursor; continue }
                if cursor == index + length { characters.removeSubrange(index...) }
                else { open.append((String(repeating: "`", count: length), index)) }
                index = characters.count
                continue
            case "*", "_", "~":
                let length = run(character, at: index)
                let before = index > 0 ? characters[index - 1] : " "
                let after = index + length < characters.count ? characters[index + length] : nil
                let marker = String(repeating: character, count: min(length, 3))
                let usable = character != "~" || length == 2
                if usable, let match = open.lastIndex(where: { $0.marker == marker }), !before.isWhitespace {
                    open.removeSubrange(match...)
                } else if usable, after == nil, !before.isLetter, !before.isNumber {
                    characters.removeSubrange(index...)
                } else if usable, let after, !after.isWhitespace,
                          character != "_" || !(before.isLetter || before.isNumber) {
                    open.append((marker, index))
                }
                index += length
                continue
            case "[" where settlesLinks:
                if bracket == nil { bracket = index }
            case "]" where settlesLinks:
                if let from = bracket {
                    let next = index + 1 < characters.count ? characters[index + 1] : nil
                    if next == "(" {
                        guard let close = characters[(index + 1)...].firstIndex(of: ")") else {
                            // The address is still arriving. Show the label alone.
                            characters.removeSubrange(index...)
                            characters.remove(at: from)
                            if from > 0, characters[from - 1] == "!" { characters.remove(at: from - 1) }
                            bracket = nil
                            index = characters.count
                            continue
                        }
                        index = close
                    } else if next == nil {
                        characters.remove(at: index)
                        characters.remove(at: from)
                        if from > 0, characters[from - 1] == "!" { characters.remove(at: from - 1) }
                        bracket = nil
                        continue
                    }
                    bracket = nil
                }
            default: break
            }
            index += 1
        }
        if let from = bracket, from < characters.count {
            characters.remove(at: from)
            if from > 0, characters[from - 1] == "!" { characters.remove(at: from - 1) }
        }
        guard !open.isEmpty else { return String(characters) }
        while characters.last?.isWhitespace == true { characters.removeLast() }
        return String(characters) + open.reversed().map(\.marker).joined()
    }
}
