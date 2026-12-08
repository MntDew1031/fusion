import Foundation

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
                items.map { "\($0.marker) \(String($0.content.characters))" }.joined(separator: "\n")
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
        let language: String?
    }

    private struct TableRow {
        let cells: [String]
        let containsUnescapedPipe: Bool
    }

    private static func isLineBreak(_ character: Character) -> Bool {
        // CRLF is a single Swift Character; other Unicode separators remain content.
        character == "\n" || character == "\r\n" || character == "\r"
    }

    /// Only complete block boundaries are promoted to Markdown while tokens
    /// are still arriving. The remainder stays literal until it is settled.
    static func stableStreamingPrefix(_ source: String) -> Substring {
        var lineStart = source.startIndex
        var stableEnd = lineStart
        var insideFence = false
        while let newline = source[lineStart...].firstIndex(where: isLineBreak) {
            let line = String(source[lineStart..<newline])
            let next = source.index(after: newline)
            if insideFence {
                if isClosingFence(line) {
                    insideFence = false
                    stableEnd = next
                }
            } else if fenceOpening(line) != nil {
                insideFence = true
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
        var openFence: String.Index?
        while let newline = source[lineStart...].firstIndex(where: isLineBreak) {
            let line = String(source[lineStart..<newline])
            if openFence != nil {
                if isClosingFence(line) { openFence = nil }
            } else if fenceOpening(line) != nil {
                openFence = lineStart
            }
            lineStart = source.index(after: newline)
        }
        if let openFence {
            return .code(before: String(source[..<openFence]), source: String(source[openFence...]))
        }
        if source.contains("|"), let newline = source.lastIndex(where: isLineBreak) {
            let sourceLines = source[...newline].split(omittingEmptySubsequences: false, whereSeparator: isLineBreak)
            let lines = sourceLines.map(String.init)
            var tableEnd: Int?
            for index in lines.indices {
                if let table = table(at: index, lines: lines, allowProjectFileLinks: false) {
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
        let prepared = prepareReferences(rawSource)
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
                guard let closing = ((index + 1)..<lines.count).first(where: { isClosingFence(lines[$0]) }) else {
                    // An unterminated fence is malformed Markdown. Preserve it
                    // verbatim instead of hiding delimiters or inventing code.
                    let content = String(source[sourceLines[index].startIndex...])
                    blocks.append(isLikelyTextualToolCall(content) ? .inertToolCall(content) : .plain(content))
                    break
                }
                let content = closing > index + 1 ?
                    String(source[sourceLines[index + 1].startIndex..<sourceLines[closing - 1].endIndex]) : ""
                if isLikelyTextualToolCall(content) {
                    blocks.append(.inertToolCall(content))
                } else {
                    let (language, path) = ChatReviewedCodeBlock.fence(opening.language)
                    if let path = path ?? ChatReviewedCodeBlock.precedingPath(index > 0 ? lines[index - 1] : nil) {
                        codePaths[blocks.count] = path
                    }
                    blocks.append(.code(language: language, content: content))
                }
                index = closing + 1
                continue
            }

            if let parsedQuote = blockQuote(at: index, lines: lines, allowProjectFileLinks: allowProjectFileLinks) {
                if case .plain = parsedQuote.block {
                    let content = String(source[sourceLines[index].startIndex..<sourceLines[parsedQuote.nextIndex - 1].endIndex])
                    blocks.append(isLikelyTextualToolCall(content) ? .inertToolCall(content) : .plain(content))
                } else {
                    blocks.append(parsedQuote.block)
                }
                index = parsedQuote.nextIndex
                continue
            }

            if let parsedTable = table(at: index, lines: lines, allowProjectFileLinks: allowProjectFileLinks) {
                let content = String(source[sourceLines[index].startIndex..<sourceLines[parsedTable.nextIndex - 1].endIndex])
                blocks.append(isLikelyTextualToolCall(content) ? .inertToolCall(content) : .table(parsedTable.table))
                index = parsedTable.nextIndex
                continue
            }

            if let heading = heading(lines[index]) {
                blocks.append(isLikelyTextualToolCall(heading.content) ? .inertToolCall(lines[index]) :
                    .heading(level: heading.level, content: inline(heading.content, allowProjectFileLinks: allowProjectFileLinks)))
                index += 1
                continue
            }

            if listItem(lines[index]) != nil {
                let start = index
                var items: [ChatMarkdownDocument.ListItem] = []
                while index < lines.count, let item = listItem(lines[index]) {
                    items.append(.init(marker: item.marker, content: inline(item.content, allowProjectFileLinks: allowProjectFileLinks)))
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
                    .paragraph(inline(content, allowProjectFileLinks: allowProjectFileLinks)))
            }
        }

        return ChatMarkdownDocument(blocks: blocks, sources: prepared.sources, codePaths: codePaths)
    }

    static func isLikelyTextualToolCall(_ source: String) -> Bool {
        let lower = source.lowercased()
        if lower.contains("<tool_call") || lower.contains("<function_call") ||
            lower.contains("tool_call:") || lower.contains("function_call:") { return true }
        if lower.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") &&
            lower.contains("\"name\"") { return true }
        return lower.contains("\"name\"") && lower.contains("\"arguments\"") &&
            (lower.contains("{") || lower.contains("["))
    }

    static func completedStreamingLinks(in source: String) -> AttributedString {
        guard source.contains("](") else { return AttributedString(source) }
        let parsed = inline(source, allowProjectFileLinks: false, onlyExplicitLinks: true)
        return parsed.runs.contains(where: { $0.link != nil }) ? parsed : AttributedString(source)
    }

    private static func prepareReferences(_ source: String) -> (body: String, sources: [ChatMarkdownDocument.Source]) {
        guard source.contains("][") && source.contains("]:") else { return (source, []) }
        let lines = source.components(separatedBy: .newlines)
        var definitions: [String: URL] = [:]
        var body: [String] = []
        var inFence = false
        for line in lines {
            if inFence {
                body.append(line)
                if isClosingFence(line) { inFence = false }
                continue
            }
            if fenceOpening(line) != nil { inFence = true; body.append(line); continue }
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
        inFence = false
        for line in body {
            if inFence {
                rendered.append(line)
                if isClosingFence(line) { inFence = false }
                continue
            }
            if fenceOpening(line) != nil { inFence = true; rendered.append(line); continue }
            var rewritten = line
            let matches = referenceUse.matches(in: line, range: NSRange(line.startIndex..<line.endIndex, in: line))
            for match in matches {
                guard let titleRange = Range(match.range(at: 1), in: line),
                      let idRange = Range(match.range(at: 2), in: line),
                      let destination = definitions[String(line[idRange]).lowercased()] else { continue }
                let title = String(line[titleRange])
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
        return sources.isEmpty ? (source, []) : (rendered.joined(separator: "\n"), sources)
    }

    private static func blockQuote(
        at index: Int,
        lines: [String],
        allowProjectFileLinks: Bool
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
            quoteLines.append(.init(depth: parsed.depth, content: inline(parsed.content, allowProjectFileLinks: allowProjectFileLinks)))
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
        allowProjectFileLinks: Bool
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
            rows.append(padded.map { inline($0, allowProjectFileLinks: allowProjectFileLinks) })
            nextIndex += 1
        }

        return (
            .init(
                headers: header.row.cells.map { inline($0, allowProjectFileLinks: allowProjectFileLinks) },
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
        _ source: String, allowProjectFileLinks: Bool, onlyExplicitLinks: Bool = false
    ) -> AttributedString {
        let safeSource = source.contains("![") ? image.stringByReplacingMatches(in: source,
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

        // Text only follows a link after an explicit click. Restrict even that
        // path to credential-free web URLs or opt-in project-relative intents.
        // Absolute paths and model-supplied custom schemes remain inert.
        let links = result.runs.compactMap { run -> (Range<AttributedString.Index>, URL?)? in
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
        for (range, link) in links {
            if let link, isAllowedWebLink(link) { continue }
            result[range].link = allowProjectFileLinks ? link.flatMap { ChatFileReference.parse($0)?.internalURL } : nil
        }
        return result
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
        guard trimmed.hasPrefix("```") else { return nil }
        let remainder = trimmed.dropFirst(3)
        guard !remainder.contains("`") else { return nil }
        let language = remainder.trimmingCharacters(in: .whitespaces)
        return FenceOpening(language: language.isEmpty ? nil : language)
    }

    private static func isClosingFence(_ line: String) -> Bool {
        line.trimmingCharacters(in: .whitespaces) == "```"
    }

    private static func heading(_ line: String) -> (level: Int, content: String)? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let level = trimmed.prefix(while: { $0 == "#" }).count
        guard (1...6).contains(level), trimmed.dropFirst(level).first == " " else { return nil }
        return (level, String(trimmed.dropFirst(level + 1)))
    }

    private static func listItem(_ line: String) -> (marker: String, content: String)? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if let first = trimmed.first, ["-", "*", "+"].contains(first) {
            let remainder = trimmed.dropFirst()
            guard remainder.first == " " else { return nil }
            return ("•", String(remainder.dropFirst()))
        }

        let digits = trimmed.prefix(while: { $0.isNumber })
        guard !digits.isEmpty else { return nil }
        let suffix = trimmed.dropFirst(digits.count)
        guard let punctuation = suffix.first, punctuation == "." || punctuation == ")",
              suffix.dropFirst().first == " " else { return nil }
        return ("\(digits)\(punctuation)", String(suffix.dropFirst(2)))
    }
}
