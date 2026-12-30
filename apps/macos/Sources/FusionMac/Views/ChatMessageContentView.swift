import SwiftUI
import FusionCore

func inlineLinkPresentation(_ content: AttributedString) -> AttributedString {
    guard content.runs.contains(where: { $0.link != nil }) else { return content }
    var display = AttributedString()
    for run in content.runs {
        let label = content[run.range]
        display += AttributedString(label)
        if let url = run.link, let address = ChatMarkdownParser.mailAddress(url) {
            let shown = String(label.characters).lowercased()
            guard shown != address.lowercased(), shown != "mailto:" + address.lowercased() else { continue }
            var suffix = AttributedString(" (\(address))")
            suffix.swiftUI.foregroundColor = .secondary
            display += suffix
            continue
        }
        guard let url = run.link, ChatMarkdownParser.isAllowedWebLink(url),
              !String(label.characters).utf8.elementsEqual(url.absoluteString.utf8),
              let host = inlineDestinationHost(url) else { continue }
        // Keep the host outside the link and the stored Markdown used by Copy.
        var suffix = AttributedString(" (\(host))")
        suffix.swiftUI.foregroundColor = .secondary
        display += suffix
    }
    return display
}

// Foundation decodes a percent-escaped IDN to Unicode even when an ordinary
// spelling of the same hostname already returns its ASCII form.
private func inlineDestinationHost(_ url: URL) -> String? {
    guard let host = url.host(percentEncoded: false) else { return nil }
    let plainHost = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._:")
    func isPlain(_ candidate: String) -> Bool {
        !candidate.isEmpty && candidate.unicodeScalars.allSatisfy(plainHost.contains)
    }
    if isPlain(host) { return host }
    if !host.unicodeScalars.allSatisfy(\.isASCII) {
        var authority = URLComponents()
        authority.scheme = "https"
        authority.host = host
        if let asciiHost = authority.url?.host(percentEncoded: false), isPlain(asciiHost) {
            return asciiHost
        }
    }
    return url.host(percentEncoded: true)
}

struct ChatMessageContentView: View {
    let source: String
    let isStreaming: Bool
    var showMemoryCitations = false
    var memoryCitation: NativeMemoryCitationReceipt?
    var verifiesPastedCitations = false
    /// Text a synced Raven model wrote. An attached file can steer it, so it follows the stricter rules.
    var isRavenReply = false
    @Environment(\.skillDraftReviewer) private var skillDraftReviewer
    @Environment(\.memoryCitationOwner) private var memoryCitationOwner
    @State private var verifiedCitation: NativeMemoryCitationReceipt?
    @State private var verifiedCitationSource: String?

    private var pastedCitationVaultID: UUID? {
        guard verifiesPastedCitations, !isStreaming, !usesPages, source.contains("[Memory: "),
              let owner = memoryCitationOwner else { return nil }
        return NativeMemoryGalaxyBookmarks.shared.record(owner)?.id
    }

    private var visibleMemoryCitation: NativeMemoryCitationReceipt? {
        guard verifiesPastedCitations else { return memoryCitation }
        guard verifiedCitation?.vaultID == pastedCitationVaultID,
              verifiedCitationSource?.utf8.elementsEqual(source.utf8) == true else { return nil }
        return verifiedCitation
    }
    var browserSources: [ChatMarkdownDocument.Source] = []
    @Environment(\.openMemoryCitation) var openMemoryCitation
    var onOpenProjectFile: ((ChatFileReference) -> Void)? = nil
    var onOpenWebLink: ((URL) -> Void)? = nil
    var prepareRun: (@MainActor (ShellSnippet) async -> PreparedShellSnippet?)? = nil
    var run: ((PreparedShellSnippet) -> Void)? = nil
    var reviewCode: (([ChatReviewedCodeBlock]) -> Void)? = nil
    var canReviewUntargetedCode = false
    @State private var document: ChatMarkdownDocument?
    @State private var parsedSource: String?
    @State private var parsedAllowsProjectFiles = false
    @State private var parsedMemoryCitation: NativeMemoryCitationReceipt?
    @State private var parsedStreaming = false
    @State private var preparedStreamingSource: String?
    @State private var preparedStableSource: String?
    @State private var streamingTail: ChatStreamingTail?
    private struct PastedCitationInput: Equatable {
        let vaultID: UUID
        let source: Data
    }

    struct ParseInput: Equatable {
        let source: String
        let isStreaming: Bool
        let allowsProjectFiles: Bool
        var memoryCitation: NativeMemoryCitationReceipt? = nil

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.source.utf8.elementsEqual(rhs.source.utf8) &&
                lhs.isStreaming == rhs.isStreaming &&
                lhs.allowsProjectFiles == rhs.allowsProjectFiles && lhs.memoryCitation == rhs.memoryCitation
        }
    }

    fileprivate static var proseLineSpacing: CGFloat {
        let font = NSFont.systemFont(ofSize: Spectrum.TypeSize.body)
        let lineHeight = font.ascender - font.descender + font.leading
        return max(0, Spectrum.TypeSize.body * Spectrum.Metric.bodyLeading - lineHeight)
    }

    var usesStreamingMarkup: Bool {
        isStreaming && source.utf8.count <= ChatMarkdownParser.maximumStreamingBytes
    }

    var permitsCodeActions: Bool { !isStreaming }

    var body: some View {
#if DEBUG && !FUSION_RELEASE_BUILD
        ChatStreamingPerformance.bodyEvaluated?(isStreaming ? "streaming" : "finished")
#endif
        if isStreaming { return ChatStreamingPerformance.interval("Streaming message body") { content } }
        return content
    }

    var usesPages: Bool {
        source.utf8.count > (isStreaming || isRavenReply ? ChatMarkdownParser.maximumStreamingBytes : ChatMessagePages.pageBytes)
    }

    private var content: some View {
        Group {
            if !isStreaming, !isRavenReply, let reviewer = skillDraftReviewer,
               let draft = ChatMarkdownParser.skillDraft(in: source) {
                VStack(alignment: .leading, spacing: 12) {
                    NativeSkillDraftCard(text: draft.text) { reviewer.draft = .init(skill: $0) }
                    if !draft.remainder.isEmpty {
                        if usesPages {
                            ChatMessagePages(source: draft.remainder)
                        } else {
                            finishedView(finishedDocument(draft.remainder))
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else if usesPages {
                ChatMessagePages(source: source, followsStream: isStreaming)
            } else if usesStreamingMarkup {
                let stableSource = parsedSource.flatMap {
                    parsedStreaming && source.utf8.starts(with: $0.utf8) ? $0 : nil
                } ?? ""
                VStack(alignment: .leading, spacing: 12) {
                    if !stableSource.isEmpty, let document {
                        ChatMarkdownDocumentView(document: document)
                    }
                    if isRavenReply {
                        // Drawn the way it will look when finished, so nothing changes shape as it settles.
                        ChatMarkdownDocumentView(document: ChatMarkdownParser.parse(
                            ChatMarkdownParser.settledStreamingTail(String(source.dropFirst(stableSource.count))), links: .ravenReply))
                    } else if preparedStreamingSource.map({ source.utf8.elementsEqual($0.utf8) }) == true,
                       preparedStableSource == stableSource, let streamingTail {
                        streamingTailView(streamingTail)
                    } else {
                        let tail = String(source.dropFirst(stableSource.count))
                        if tail.contains("](") {
                            streamingTailView(ChatMarkdownParser.provisionalStreamingTail(tail))
                        } else {
                            streamingProse(tail)
                        }
                    }
                    sourcesView(document?.sources ?? [])
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else if isStreaming {
                if ChatMarkdownParser.isLikelyTextualToolCall(source) {
                    ChatInertToolCallView(source: source)
                } else {
                    Text(source).lineSpacing(ChatMessageContentView.proseLineSpacing).frame(maxWidth: .infinity, alignment: .leading)
                }
            } else if document == nil || parsedSource.map({ source.utf8.elementsEqual($0.utf8) }) != true ||
                        parsedAllowsProjectFiles != (onOpenProjectFile != nil) || parsedMemoryCitation != visibleMemoryCitation {
                if isRavenReply || visibleMemoryCitation != nil || source.contains("](") || (source.contains("][") && source.contains("]:")) {
                    finishedView(finishedDocument())
                } else {
                    Text(source)
                        .lineSpacing(ChatMessageContentView.proseLineSpacing)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else if let document {
                finishedView(document)
            }
        }
        .textSelection(.enabled)
        .environment(\.openURL, OpenURLAction { url in
            if let path = NativeMemoryCitationReceipt.path(from: url),
               !isStreaming, let memoryCitation = visibleMemoryCitation,
               memoryCitation.permits(path, vaultID: memoryCitation.vaultID),
               let openMemoryCitation {
                openMemoryCitation(.init(path: path, receipt: memoryCitation))
                return .handled
            }
            if let reference = ChatFileReference.decodeInternal(url) {
                guard !isStreaming, let onOpenProjectFile else { return .discarded }
                onOpenProjectFile(reference)
                return .handled
            }
            if isRavenReply ? ChatMarkdownParser.isAllowedRavenLink(url) : ChatMarkdownParser.isAllowedWebLink(url),
               let onOpenWebLink {
                onOpenWebLink(url)
                return .handled
            }
            return .discarded
        })
        .task(id: pastedCitationVaultID.map { PastedCitationInput(vaultID: $0, source: Data(source.utf8)) }) {
            guard let owner = memoryCitationOwner, pastedCitationVaultID != nil else { return }
            let result = await NativeMemoryVaultAccess.shared.verifyPastedCitations(source, profile: owner)
            guard !Task.isCancelled else { return }
            verifiedCitationSource = source
            verifiedCitation = result
        }
        .task(id: ParseInput(source: source, isStreaming: isStreaming, allowsProjectFiles: onOpenProjectFile != nil, memoryCitation: visibleMemoryCitation)) {
            guard !Task.isCancelled, !usesPages else { return }
            if isStreaming {
                guard usesStreamingMarkup else { return }
                let prefix = String(ChatMarkdownParser.stableStreamingPrefix(source))
                let parsed = prefix.isEmpty ? nil :
                    (parsedSource.map({ prefix.utf8.elementsEqual($0.utf8) }) == true && parsedStreaming ?
                     document : ChatMarkdownParser.parse(prefix, links: isRavenReply ? .ravenReply : .web))
                let tail = ChatMarkdownParser.provisionalStreamingTail(String(source.dropFirst(prefix.count)))
                guard !Task.isCancelled else { return }
                document = parsed
                parsedSource = prefix
                parsedAllowsProjectFiles = false
                parsedStreaming = true
                streamingTail = tail
                preparedStreamingSource = source
                preparedStableSource = prefix
                return
            }
            let parsed = finishedDocument()
            guard !Task.isCancelled else { return }
            document = parsed
            parsedMemoryCitation = visibleMemoryCitation
            parsedSource = source
            parsedAllowsProjectFiles = onOpenProjectFile != nil
            parsedStreaming = false
            preparedStreamingSource = nil
        }
    }

    private func finishedDocument(_ remainder: String? = nil) -> ChatMarkdownDocument {
        let source = remainder ?? source
        if isRavenReply { return ChatMarkdownParser.parse(source, links: .ravenReply) }
        let parsed = ChatMarkdownParser.parse(source, allowProjectFileLinks: onOpenProjectFile != nil)
        return (showMemoryCitations || verifiesPastedCitations) && source.contains("[Memory: ")
            ? parsed.presentingMemoryCitations(visibleMemoryCitation) : parsed
    }

    private func finishedView(_ document: ChatMarkdownDocument) -> some View {
        let allowedPrepare: (@MainActor (ShellSnippet) async -> PreparedShellSnippet?)?
        let allowedRun: ((PreparedShellSnippet) -> Void)?
        let allowedReview: (([ChatReviewedCodeBlock]) -> Void)?
        if permitsCodeActions {
            allowedPrepare = prepareRun
            allowedRun = run
            allowedReview = reviewCode
        } else {
            allowedPrepare = nil
            allowedRun = nil
            allowedReview = nil
        }
        return VStack(alignment: .leading, spacing: 12) {
            ChatMarkdownDocumentView(document: document,
                prepareRun: allowedPrepare, run: allowedRun, reviewCode: allowedReview,
                canReviewUntargetedCode: canReviewUntargetedCode)
            sourcesView(document.sources)
        }
    }

    private func streamingProse(_ source: String) -> some View {
        Text(inlineLinkPresentation(ChatMarkdownParser.completedStreamingLinks(in: source)))
            .lineSpacing(ChatMessageContentView.proseLineSpacing)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func sourceLabel(_ item: ChatMarkdownDocument.Source, number: Int) -> String {
        let label = "[\(number)] \(item.title)"
        guard isRavenReply, let host = inlineDestinationHost(item.destination) else { return label }
        return label + " (\(host))"
    }

    @ViewBuilder
    private func sourcesView(_ sources: [ChatMarkdownDocument.Source]) -> some View {
        let memoryPaths = visibleMemoryCitation?.paths ?? []
        let webSources = (sources + browserSources).filter { ChatMarkdownParser.isAllowedWebLink($0.destination) }
        if !webSources.isEmpty || !memoryPaths.isEmpty {
            VStack(alignment: .leading, spacing: 5) {
                Text("Sources").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(Array(webSources.enumerated()), id: \.offset) { index, item in
                    Button(sourceLabel(item, number: index + 1)) { onOpenWebLink?(item.destination) }
                        .buttonStyle(.link)
                        .disabled(onOpenWebLink == nil)
                        .help(item.destination.absoluteString)
                }
                ForEach(Array(memoryPaths.enumerated()), id: \.offset) { index, path in
                    Button("[\(webSources.count + index + 1)] \(path)") {
                        guard let memoryCitation = visibleMemoryCitation, memoryCitation.permits(path, vaultID: memoryCitation.vaultID) else { return }
                        openMemoryCitation?(.init(path: path, receipt: memoryCitation))
                    }
                    .buttonStyle(.link)
                    .disabled(openMemoryCitation == nil)
                    .help(path)
                }
            }
            .accessibilityElement(children: .contain)
        }
    }

    @ViewBuilder
    private func streamingTailView(_ tail: ChatStreamingTail) -> some View {
        switch tail {
        case .literal(let source):
            if !source.isEmpty {
                if ChatMarkdownParser.isLikelyTextualToolCall(source) {
                    ChatInertToolCallView(source: source)
                } else {
                    streamingProse(source)
                }
            }
        case .code(let before, let source):
            if !before.isEmpty {
                streamingProse(before)
            }
            if ChatMarkdownParser.isLikelyTextualToolCall(source) {
                ChatInertToolCallView(source: source)
            } else {
                Text(source)
                    .font(.system(size: Spectrum.TypeSize.small, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Spectrum.Space.md)
                    .background(Spectrum.raised, in: RoundedRectangle(cornerRadius: Spectrum.Radius.lg))
                    .overlay {
                        RoundedRectangle(cornerRadius: Spectrum.Radius.lg).strokeBorder(Spectrum.subtleSeparator)
                    }
                    .accessibilityLabel("Code in progress: \(source)")
            }
        case .table(let document, let remainder):
            ChatMarkdownDocumentView(document: document)
            if !remainder.isEmpty {
                streamingProse(remainder)
            }
        }
    }
}

struct ChatMessagePages: View {
    nonisolated static let pageBytes = 16 * 1_024
    let source: String
    var followsStream = false
    @State private var pages: [String] = []
    @State private var index = 0

    nonisolated static func split(_ source: String) -> [String] {
        let bytes = Array(source.utf8)
        var result: [String] = []
        var start = 0
        while start < bytes.count {
            var end = min(start + pageBytes, bytes.count)
            while end < bytes.count && (bytes[end] & 0xc0) == 0x80 { end -= 1 }
            result.append(String(decoding: bytes[start..<end], as: UTF8.self))
            start = end
        }
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.sm) {
            if pages.indices.contains(index) {
                Text(pages[index]).frame(maxWidth: .infinity, alignment: .leading)
                HStack {
                    Button("Previous page") { index -= 1 }.disabled(index == 0)
                    Text("Page \(index + 1) of \(pages.count)")
                    Button("Next page") { index += 1 }.disabled(index + 1 == pages.count)
                }
                .font(.caption)
                .accessibilityIdentifier("chat.message.pagination")
            }
        }
        .task(id: source) {
            let rendered = await Task.detached(priority: .userInitiated) { [source] in Self.split(source) }.value
            guard !Task.isCancelled else { return }
            let wasAtTail = pages.isEmpty || index == pages.count - 1
            index = followsStream && wasAtTail ? max(0, rendered.count - 1) : min(index, max(0, rendered.count - 1))
            pages = rendered
        }
    }
}

private struct ChatMarkdownDocumentView: View {
    let document: ChatMarkdownDocument
    var prepareRun: (@MainActor (ShellSnippet) async -> PreparedShellSnippet?)? = nil
    var run: ((PreparedShellSnippet) -> Void)? = nil
    var reviewCode: (([ChatReviewedCodeBlock]) -> Void)? = nil
    var canReviewUntargetedCode = false

    private var fileBlocks: [ChatReviewedCodeBlock] {
        document.codePaths.keys.sorted().compactMap { index in
            guard case .code(let language, let text) = document.blocks[index] else { return nil }
            return ChatReviewedCodeBlock(text: text, pathHint: document.codePaths[index],
                deletesFile: language == "delete" && text.isEmpty)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let reviewCode {
                let files = fileBlocks
                if (2...NativeProjectCheckpointStore.maximumFileCount).contains(files.count),
                   Set(files.compactMap(\.pathHint)).count == files.count {
                    Button("Review \(files.count) files", systemImage: "doc.on.doc") { reviewCode(files) }
                        .accessibilityIdentifier("chat.code.reviewBundle")
                }
            }
            ForEach(Array(document.blocks.enumerated()), id: \.offset) { index, block in
                blockView(block, index: index)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func blockView(_ block: ChatMarkdownDocument.Block, index: Int) -> some View {
        switch block {
        case .heading(let level, let content):
            Text(inlineLinkPresentation(content))
                .font(headingFont(level))
                .fontWeight(level <= 2 ? .bold : .semibold)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .paragraph(let content):
            Text(inlineLinkPresentation(content))
                .lineSpacing(ChatMessageContentView.proseLineSpacing).frame(maxWidth: .infinity, alignment: .leading)
        case .list(let items):
            VStack(alignment: .leading, spacing: 5) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(item.marker)
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 18, alignment: .trailing)
                        Text(inlineLinkPresentation(item.content))
                            .lineSpacing(ChatMessageContentView.proseLineSpacing)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        case .blockQuote(let quote):
            if ChatMarkdownParser.isLikelyTextualToolCall(quote.visibleText) {
                ChatInertToolCallView(source: quote.visibleText)
            } else {
                ChatMarkdownBlockQuoteView(quote: quote)
            }
        case .table(let table):
            ChatMarkdownTableView(table: table)
        case .code(let language, let content):
            let path = document.codePaths[index]
            let eligible = ChatReviewedCodeBlock.isEligible(language: language, path: path,
                hasEditorSelection: canReviewUntargetedCode)
            ChatCodeBlockView(language: language, content: content, prepareRun: prepareRun, run: run,
                apply: (eligible ? reviewCode : nil).map { review in
                    { review([.init(text: content, pathHint: path,
                        deletesFile: language == "delete" && content.isEmpty && path != nil)]) }
                })
        case .inertToolCall(let content):
            ChatInertToolCallView(source: content)
        case .plain(let content):
            Text(content)
                .font(.system(.body, design: .monospaced))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: .title2
        case 2: .title3
        case 3: .headline
        default: .subheadline
        }
    }
}

private struct ChatInertToolCallView: View {
    let source: String

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(source)
                .font(.system(size: Spectrum.TypeSize.small, design: .monospaced))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(Spectrum.Space.md)
                .background(Spectrum.raised, in: RoundedRectangle(cornerRadius: Spectrum.Radius.lg))
            Text(ChatMarkdownParser.textualToolWarning)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

private struct ChatMarkdownBlockQuoteView: View {
    let quote: ChatMarkdownDocument.BlockQuote

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(Array(quote.lines.enumerated()), id: \.offset) { _, line in
                Text(inlineLinkPresentation(line.content))
                    .foregroundStyle(Spectrum.body)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, minHeight: 18, alignment: .leading)
                    .padding(.leading, CGFloat(line.depth * 6 + 4))
                    .overlay(alignment: .leading) {
                        // The text determines row height. These bars only fill
                        // that finite overlay and cannot expand the transcript.
                        HStack(spacing: 4) {
                            ForEach(0..<line.depth, id: \.self) { _ in
                                RoundedRectangle(cornerRadius: 1)
                                    .fill(Spectrum.edge)
                                    .frame(width: 2)
                            }
                        }
                        .accessibilityHidden(true)
                    }
            }
        }
        .padding(.vertical, 2)
        .accessibilityLabel(quote.accessibilityLabel)
        .accessibilityElement(children: .contain)
    }
}

private struct ChatMarkdownTableView: View {
    let table: ChatMarkdownDocument.Table

    var body: some View {
        ScrollView(.horizontal) {
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow {
                    ForEach(table.headers.indices, id: \.self) { index in
                        cell(
                            table.headers[index],
                            alignment: table.alignments[index],
                            isHeader: true
                        )
                        .gridColumnAlignment(gridAlignment(table.alignments[index]))
                    }
                }
                ForEach(table.rows.indices, id: \.self) { rowIndex in
                    GridRow {
                        ForEach(table.headers.indices, id: \.self) { columnIndex in
                            let content = table.rows[rowIndex][columnIndex]
                            cell(content, alignment: table.alignments[columnIndex], isHeader: false)
                        }
                    }
                }
            }
            .fixedSize(horizontal: true, vertical: false)
        }
        .padding(8)
        .background(Spectrum.raised.opacity(0.55))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay {
            RoundedRectangle(cornerRadius: 6).strokeBorder(Spectrum.edge.opacity(0.55))
        }
    }

    private func cell(
        _ content: AttributedString,
        alignment: ChatMarkdownDocument.Table.Alignment,
        isHeader: Bool
    ) -> some View {
        Text(inlineLinkPresentation(content))
            .font(isHeader ? .callout.weight(.semibold) : .body)
            .foregroundStyle(isHeader ? Spectrum.text : Spectrum.body)
            .fixedSize(horizontal: false, vertical: true)
            .frame(minWidth: 96, maxWidth: 360, alignment: frameAlignment(alignment))
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(isHeader ? Spectrum.interactive.opacity(0.75) : .clear)
            .overlay(alignment: .trailing) {
                Rectangle().fill(Spectrum.edge.opacity(0.4)).frame(width: 1)
            }
            .overlay(alignment: .bottom) {
                Rectangle().fill(Spectrum.edge.opacity(0.4)).frame(height: 1)
            }
    }

    private func gridAlignment(_ alignment: ChatMarkdownDocument.Table.Alignment) -> HorizontalAlignment {
        switch alignment {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
    }

    private func frameAlignment(_ alignment: ChatMarkdownDocument.Table.Alignment) -> Alignment {
        switch alignment {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
    }
}
