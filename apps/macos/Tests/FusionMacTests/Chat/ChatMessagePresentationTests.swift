import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import FusionMac

final class ChatMessagePresentationTests: XCTestCase {
    func testReferenceLinksProduceNumberedSourcesWithoutLoadingRemoteImages() {
        let source = """
        Read [First][one] and [Second][two]. ![remote diagram](https://images.example.test/diagram.png)

        [one]: https://example.test/first
        [two]: https://example.test/second
        """
        let document = ChatMarkdownParser.parse(source)
        XCTAssertEqual(document.sources.map(\.number), [1, 2])
        XCTAssertEqual(document.sources.map(\.title), ["First", "Second"])
        XCTAssertEqual(document.sources.map(\.destination.absoluteString),
                       ["https://example.test/first", "https://example.test/second"])
        XCTAssertFalse(document.visibleText.contains("[one]:"))
        XCTAssertTrue(document.visibleText.contains("remote diagram"))
        XCTAssertFalse(document.visibleText.contains("diagram.png"))
        guard case .paragraph(let paragraph) = document.blocks.first else { return XCTFail("Expected paragraph") }
        XCTAssertEqual(paragraph.runs.compactMap(\.link).count, 3)
    }

    func testReferenceDefinitionBehaviorUsingExistingParserSurface() {
        let document = ChatMarkdownParser.parse("Read [source][one].\n\n[one]: https://example.test/one")
        XCTAssertEqual(document.visibleText, "Read source.")
        guard case .paragraph(let paragraph) = document.blocks.first else { return XCTFail("Expected paragraph") }
        XCTAssertEqual(paragraph.runs.compactMap(\.link), [URL(string: "https://example.test/one")!])
    }

    func testUnsafeReferenceDefinitionStaysVisibleAndCannotBecomeSource() {
        let source = "[secret][x]\n\n[x]: file:///etc/passwd"
        let document = ChatMarkdownParser.parse(source)
        XCTAssertTrue(document.sources.isEmpty)
        XCTAssertTrue(document.visibleText.contains("[x]: file:///etc/passwd"))
    }

    func testMismatchedLinkDestinationsArePreservedInDisplay() {
        let document = ChatMarkdownParser.parse(
            "[safe.example](https://different.example.test/path) and [other](https://another.example.test/page)")
        guard case .paragraph(let paragraph) = document.blocks.first else { return XCTFail("Expected paragraph") }
        XCTAssertEqual(inlineLinkPresentation(paragraph).runs.compactMap { $0.link?.absoluteString },
                       ["https://different.example.test/path", "https://another.example.test/page"])
    }

    func testInlineDestinationHostsFollowEachMismatchedLinkOutsideItsClickTarget() throws {
        let source = "Read [the docs](https://docs.example/guide), " +
            "[https://visible.example](https://actual.example/path), then " +
            "[https://same.example/path](https://same.example/path)."
        let document = ChatMarkdownParser.parse(source)
        guard case .paragraph(let content) = document.blocks.first else { return XCTFail("Expected paragraph") }
        let display = inlineLinkPresentation(content)
        XCTAssertEqual(String(display.characters),
                       "Read the docs (docs.example), https://visible.example (actual.example), then https://same.example/path.")
        XCTAssertEqual(display.runs.filter { $0.link != nil }.map { String(display[$0.range].characters) },
                       ["the docs", "https://visible.example", "https://same.example/path"])
        let suffixes = display.runs.filter { $0.swiftUI.foregroundColor == .secondary }
        XCTAssertEqual(suffixes.map { String(display[$0.range].characters) }, [" (docs.example)", " (actual.example)"])
        XCTAssertTrue(suffixes.allSatisfy { $0.link == nil })
        XCTAssertEqual(document.visibleText, "Read the docs, https://visible.example, then https://same.example/path.")
    }

    func testInlineDestinationHostDisplaysFullPunycodeInTableCell() throws {
        for host in ["bücher.example", "b%C3%BCcher.example"] {
            let document = ChatMarkdownParser.parse("| Guide |\n| --- |\n| [Library](https://\(host)/guide) |")
            guard case .table(let table) = document.blocks.first else { return XCTFail("Expected table") }
            let cell = try XCTUnwrap(table.rows.first?.first)
            let display = inlineLinkPresentation(cell)
            XCTAssertEqual(String(display.characters), "Library (xn--bcher-kva.example)")
            XCTAssertEqual(display.runs.filter { $0.link != nil }.map { String(display[$0.range].characters) }, ["Library"])
        }
    }

    func testUnexpectedEscapedHostCharactersStayEscapedInDisplay() {
        let document = ChatMarkdownParser.parse("[label](https://one%0Atwo.example/path)")
        guard case .paragraph(let content) = document.blocks.first else { return XCTFail("Expected paragraph") }
        XCTAssertEqual(String(inlineLinkPresentation(content).characters), "label (one%0Atwo.example)")
    }

    func testAdjacentLinksWithSameDestinationKeepIndividualHosts() {
        let document = ChatMarkdownParser.parse("[one](https://same.example)[two](https://same.example)")
        guard case .paragraph(let content) = document.blocks.first else { return XCTFail("Expected paragraph") }
        XCTAssertEqual(String(inlineLinkPresentation(content).characters), "one (same.example)two (same.example)")
    }

    func testStreamingHostWaitsForCompletionAndKeepsEarlierSuffix() {
        let first = "Read [docs](https://docs.example/guide)"
        let partial = first + " and [library](https://bücher.example/guide"
        let pending = ChatMarkdownParser.completedStreamingLinks(in: partial)
        XCTAssertEqual(pending.runs.compactMap { $0.link?.absoluteString }, ["https://docs.example/guide"])
        XCTAssertEqual(String(inlineLinkPresentation(pending).characters),
                       "Read docs (docs.example) and [library](https://bücher.example/guide")
        let finished = partial + ")"
        let streamed = inlineLinkPresentation(ChatMarkdownParser.completedStreamingLinks(in: finished))
        XCTAssertEqual(String(streamed.characters), "Read docs (docs.example) and library (xn--bcher-kva.example)")
        guard case .paragraph(let final)? = ChatMarkdownParser.parse(finished).blocks.first else {
            return XCTFail("Expected final paragraph")
        }
        XCTAssertEqual(streamed, inlineLinkPresentation(final))
    }

    func testTextualToolCallsStayVisibleAsInertCodeWithWarning() {
        let warning = "This looked like a tool call, so Fusion didn't run it."
        for source in [
            #"{"name":"delete_file","arguments":{"path":"/tmp/example"}}"#,
            #"<tool_call>{"name":"delete_file","arguments":{}}</tool_call>"#,
            #"tool_call: delete_file({"path":"/tmp/example"})"#,
        ] {
            let document = ChatMarkdownParser.parse(source)
            XCTAssertEqual(document.visibleText, source)
            guard case .inertToolCall(let displayed) = document.blocks.first else {
                return XCTFail("Expected inert code for \(source)")
            }
            XCTAssertEqual(displayed, source)
            XCTAssertEqual(ChatMarkdownParser.textualToolWarning, warning)
            XCTAssertTrue(ChatMarkdownParser.isLikelyTextualToolCall(source))
        }
        XCTAssertTrue(ChatMarkdownParser.isLikelyTextualToolCall("<tool_call"), "Streaming prefix must warn before completion")
        XCTAssertFalse(ChatMarkdownParser.isLikelyTextualToolCall("The tool call was declined."))
    }

    func testPlainJSONWithANameRemainsReplyText() {
        let source = #"{"name":"Garden notes","kind":"document"}"#
        let document = ChatMarkdownParser.parse(source)
        guard case .paragraph = document.blocks.first else {
            return XCTFail("A regular JSON object was displayed as a tool call")
        }
        XCTAssertEqual(document.visibleText, source)
        XCTAssertFalse(ChatMarkdownParser.isLikelyTextualToolCall(source))
    }

    func testFencedJSONKeepsItsLanguageAndLiteralContent() {
        let body = #"{"name":"replaceFile","arguments":{"path":"notes.txt"}}"#
        let source = "```json\n" + body + "\n```"
        XCTAssertEqual(ChatMarkdownParser.parse(source).blocks, [.code(language: "json", content: body)])
    }

    func testToolLookingTextInsideMarkdownBlocksStillReceivesAnInertWarning() {
        let call = #"{"name":"delete_file","arguments":{}}"#
        for source in ["# " + call, "- " + call, "| Call |\n| --- |\n| " + call + " |"] {
            XCTAssertEqual(ChatMarkdownParser.parse(source).blocks, [.inertToolCall(source)])
        }
    }

    func testUnclosedCodeFenceKeepsToolTextWarning() {
        let source = "```json\n" + #"<tool_call>{"name":"delete_file","arguments":{}}</tool_call>"#
        XCTAssertEqual(ChatMarkdownParser.parse(source).blocks, [.inertToolCall(source)])
    }

    func testProjectLinksAreOptInAndNeverAcceptModelSuppliedInternalSchemes() throws {
        let source = "[file](src/main.swift) [outside](/etc/passwd) [injected](fusion-project-file://reference/src/main.swift) [web](https://example.com)"
        let ordinary = ChatMarkdownParser.parse(source)
        let enabled = ChatMarkdownParser.parse(source, allowProjectFileLinks: true)
        guard case .paragraph(let ordinaryText) = ordinary.blocks.first,
              case .paragraph(let enabledText) = enabled.blocks.first else { return XCTFail("Expected paragraph") }
        XCTAssertEqual(ordinaryText.runs.compactMap(\.link), [URL(string: "https://example.com")!])
        let links = enabledText.runs.compactMap(\.link)
        XCTAssertEqual(links.count, 2)
        XCTAssertEqual(links.first.flatMap(ChatFileReference.decodeInternal)?.relativeComponents, ["src", "main.swift"])
        XCTAssertEqual(links.last, URL(string: "https://example.com"))
        XCTAssertEqual(ordinary.visibleText, enabled.visibleText)
    }

    func testParsesRequestedSafeMarkdownBlocksAndInlinePresentation() throws {
        let document = ChatMarkdownParser.parse("""
        # Release **ready**

        - First *item*
        2. Second `item`

        Read [details](https://example.com/docs).
        """)

        XCTAssertEqual(document.blocks.count, 3)
        guard case .heading(let level, let heading) = document.blocks[0] else {
            return XCTFail("Expected heading")
        }
        XCTAssertEqual(level, 1)
        XCTAssertEqual(String(heading.characters), "Release ready")
        XCTAssertTrue(heading.runs.contains(where: {
            $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true
        }))
        guard case .list(let items) = document.blocks[1] else { return XCTFail("Expected list") }
        XCTAssertEqual(items.map(\.marker), ["•", "2."])
        XCTAssertEqual(items.map { String($0.content.characters) }, ["First item", "Second item"])
        XCTAssertTrue(items[0].content.runs.contains(where: {
            $0.inlinePresentationIntent?.contains(.emphasized) == true
        }))
        XCTAssertTrue(items[1].content.runs.contains(where: {
            $0.inlinePresentationIntent?.contains(.code) == true
        }))
        guard case .paragraph(let paragraph) = document.blocks[2] else {
            return XCTFail("Expected paragraph")
        }
        XCTAssertEqual(String(paragraph.characters), "Read details.")
        XCTAssertEqual(
            paragraph.runs.compactMap(\.link),
            [URL(string: "https://example.com/docs")!],
            "A safe web link should require and support an explicit user click"
        )
    }

    func testNestedMixedListsKeepDepthAndOrderedMarkersInVisibleText() {
        let document = ChatMarkdownParser.parse("""
        1. Parent
          - Child
            3. Grandchild
        2. Sibling
        """)
        guard case .list(let items) = document.blocks.first else { return XCTFail("Expected a list") }
        XCTAssertEqual(items.map(\.marker), ["1.", "•", "3.", "2."])
        XCTAssertEqual(items.map { String($0.content.characters) }, ["Parent", "Child", "Grandchild", "Sibling"])
        XCTAssertEqual(document.visibleText, "1. Parent\n  • Child\n    3. Grandchild\n2. Sibling")
        XCTAssertEqual(document.presentingMemoryCitations(nil).blocks, document.blocks)
    }

    func testBulletTasksRecognizeBothCheckedCasesWithoutChangingOtherBracketsOrCode() {
        let source = """
        - [x] Lower checked
        - [X] Upper checked
        - [ ] Open
        - [x]ray remains ordinary
        - [note] remains ordinary

        ```text
        - [x] Literal code
          2. Literal nested code
        ```
        """
        let document = ChatMarkdownParser.parse(source)
        XCTAssertEqual(document.blocks.count, 2)
        guard case .list(let items) = document.blocks.first, items.count == 5 else {
            return XCTFail("Expected five list items")
        }
        XCTAssertEqual(items.map { String($0.content.characters) },
                       ["Lower checked", "Upper checked", "Open", "[x]ray remains ordinary", "[note] remains ordinary"])
        XCTAssertEqual(items[0].marker, items[1].marker)
        XCTAssertNotEqual(items[0].marker, items[2].marker)
        XCTAssertNotEqual(items[0].marker, "•")
        XCTAssertNotEqual(items[2].marker, "•")
        XCTAssertEqual(items[3].marker, "•")
        XCTAssertEqual(items[4].marker, "•")
        guard document.blocks.count > 1, case .code(let language, let content) = document.blocks[1] else {
            return XCTFail("Expected a fenced code block")
        }
        XCTAssertEqual(language, "text")
        XCTAssertEqual(content, "- [x] Literal code\n  2. Literal nested code")
    }

    func testFencedCodePreservesCharactersAndLanguageWithoutInlineInterpretation() throws {
        let source = """
        ```swift
        let token = "**not emphasis**"
        print(token)
        ```
        """
        let document = ChatMarkdownParser.parse(source)
        XCTAssertEqual(document.blocks.count, 1)
        guard case .code(let language, let content) = document.blocks[0] else {
            return XCTFail("Expected code block")
        }
        XCTAssertEqual(language, "swift")
        XCTAssertEqual(content, "let token = \"**not emphasis**\"\nprint(token)")
    }

    func testALongerFenceHoldsShorterOnes() throws {
        let inner = "# Release notes\n\n```sh\ngit log\n```\n\nThen [link][1] stays."
        for ticks in ["````", "``````"] {
            let source = "Here is the draft:\n\n\(ticks)markdown\n\(inner)\n\(ticks)\n\nAfter"
            let document = ChatMarkdownParser.parse(source)
            XCTAssertEqual(document.blocks.count, 3)
            guard case .code(let language, let content) = document.blocks[1] else { return XCTFail("Expected one code block") }
            XCTAssertEqual(language, "markdown")
            XCTAssertEqual(content, inner)

            // While it arrives, nothing inside the block is treated as finished.
            let arriving = String(source.prefix(upTo: try XCTUnwrap(source.range(of: "\n\nThen")).upperBound)) + "\n"
            XCTAssertEqual(ChatMarkdownParser.stableStreamingPrefix(arriving), "Here is the draft:\n\n")
            guard case .code(_, let raw) = ChatMarkdownParser.provisionalStreamingTail(arriving) else { return XCTFail("Expected open code") }
            XCTAssertTrue(raw.hasPrefix(ticks))
            XCTAssertTrue(ChatMarkdownParser.settledStreamingTail(arriving).hasSuffix("\n" + ticks))
        }
        // A closing fence may be longer than its opening, never shorter.
        XCTAssertEqual(ChatMarkdownParser.parse("```\na\n````\nb").blocks.count, 2)
        XCTAssertEqual(ChatMarkdownParser.parse("````\na\n```").visibleText, "````\na\n```")
    }

    func testUnterminatedFenceAndMalformedInlineRemainVisible() throws {
        let unterminated = "Before\n```swift\nlet value = **raw"
        let document = ChatMarkdownParser.parse(unterminated)
        XCTAssertEqual(document.visibleText, unterminated)

        let malformedInline = "Keep **unfinished emphasis and [unfinished link]("
        let inline = ChatMarkdownParser.parse(malformedInline)
        XCTAssertEqual(inline.visibleText, malformedInline)
    }

    func testParsesBoundedBlockQuoteWithNestingBlankLineAndSafeInlineContent() throws {
        let document = ChatMarkdownParser.parse("""
        Before

        > Quoted **strong** text with [details](https://example.com/docs).
        >
        > > Nested `code` with [local](file:///private/secret).

        After
        """)

        XCTAssertEqual(document.blocks.count, 3)
        guard case .blockQuote(let quote) = document.blocks[1] else {
            return XCTFail("Expected block quote")
        }
        XCTAssertEqual(quote.lines.map(\.depth), [1, 1, 2])
        XCTAssertEqual(
            quote.lines.map { String($0.content.characters) },
            ["Quoted strong text with details.", "", "Nested code with local."]
        )
        XCTAssertEqual(quote.maximumDepth, 2)
        XCTAssertEqual(quote.accessibilityLabel, "Quoted text")
        XCTAssertTrue(quote.lines[0].content.runs.contains(where: {
            $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true
        }))
        XCTAssertEqual(
            quote.lines[0].content.runs.compactMap(\.link),
            [URL(string: "https://example.com/docs")!]
        )
        XCTAssertTrue(quote.lines[2].content.runs.contains(where: {
            $0.inlinePresentationIntent?.contains(.code) == true
        }))
        XCTAssertFalse(quote.lines[2].content.runs.contains(where: { $0.link != nil }))
        XCTAssertEqual(
            document.visibleText,
            "Before\nQuoted strong text with details.\n\nNested code with local.\nAfter"
        )
    }

    func testBlockQuoteBoundsFallBackWithoutDroppingOriginalMarkdown() {
        let tooDeep = "> > > > > > > > > still visible"
        let deepDocument = ChatMarkdownParser.parse(tooDeep)
        XCTAssertEqual(deepDocument.blocks, [.plain(tooDeep)])
        XCTAssertEqual(deepDocument.visibleText, tooDeep)

        let tooManyLines = (0...256).map { "> quoted line \($0)" }.joined(separator: "\n")
        let longDocument = ChatMarkdownParser.parse(tooManyLines)
        XCTAssertEqual(longDocument.blocks, [.plain(tooManyLines)])
        XCTAssertEqual(longDocument.visibleText, tooManyLines)
    }

    func testBlockQuoteStopsBeforeAdjacentBlocksAndToolLookingTextStaysInert() {
        let source = """
        > tool_call: delete_everything()
        # Heading
        ```shell
        > remains literal code, not a nested quote
        rm -rf /
        ```
        """
        let document = ChatMarkdownParser.parse(source)

        XCTAssertEqual(document.blocks.count, 3)
        guard case .blockQuote(let quote) = document.blocks[0],
              case .heading = document.blocks[1],
              case .code(let language, let code) = document.blocks[2] else {
            return XCTFail("Expected inert quote, heading, and code blocks")
        }
        XCTAssertEqual(quote.visibleText, "tool_call: delete_everything()")
        XCTAssertEqual(language, "shell")
        XCTAssertEqual(code, "> remains literal code, not a nested quote\nrm -rf /")
    }

    func testParsesAlignedPipeTableWithEscapedPipesAndSafeInlineContent() throws {
        let document = ChatMarkdownParser.parse("""
        Before

        | Name | Status | Documentation |
        | :--- | :----: | ----: |
        | **Build** | `ready` | [Details](https://example.com/docs) |
        | Escaped \\| value | 42 | plain |
        | Unsafe | text | [Local](file:///private/secret) |

        After
        """)

        XCTAssertEqual(document.blocks.count, 3)
        guard case .table(let table) = document.blocks[1] else {
            return XCTFail("Expected table")
        }
        XCTAssertEqual(table.headers.map { String($0.characters) }, ["Name", "Status", "Documentation"])
        XCTAssertEqual(table.alignments, [.leading, .center, .trailing])
        XCTAssertEqual(
            table.rows.map { $0.map { String($0.characters) } },
            [
                ["Build", "ready", "Details"],
                ["Escaped | value", "42", "plain"],
                ["Unsafe", "text", "Local"],
            ]
        )
        XCTAssertTrue(table.rows[0][0].runs.contains(where: {
            $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true
        }))
        XCTAssertTrue(table.rows[0][1].runs.contains(where: {
            $0.inlinePresentationIntent?.contains(.code) == true
        }))
        XCTAssertEqual(table.rows[0][2].runs.compactMap(\.link), [URL(string: "https://example.com/docs")!])
        XCTAssertFalse(table.rows[2][2].runs.contains(where: { $0.link != nil }))
    }

    func testTableFallbackPreservesMalformedOrOversizedSourceWithoutContentLoss() {
        assertParagraphFallback(
            "Name | Status\n-- | ---\nBuild | ready",
            "A delimiter cell needs at least three hyphens"
        )

        let oversizedColumns = (0...32).map { "Column \($0)" }.joined(separator: " | ")
        assertParagraphFallback(
            "\(oversizedColumns)\n\((0...32).map { _ in "---" }.joined(separator: " | "))\n" +
            "\((0...32).map { "value \($0)" }.joined(separator: " | "))",
            "A table wider than 32 columns must remain fully visible source"
        )

        let tooManyRows = (["Name | Status", "--- | ---"] +
            (0...256).map { "entry \($0) | ready" }).joined(separator: "\n")
        assertParagraphFallback(
            tooManyRows,
            "A table with more than 256 body rows must not render a partial native table"
        )

        assertParagraphFallback(
            "Name | Status\n--- | ---\nBuild | ready | extra",
            "Overflow cells must not be discarded"
        )
    }

    func testRaggedTablePadsMissingCellsButOverflowFallsBackAsWholeTable() {
        let ragged = ChatMarkdownParser.parse("""
        Name | Status | Score
        --- | :---: | ---:
        Build | ready
        """)
        guard case .table(let table) = ragged.blocks.first else {
            return XCTFail("Expected ragged table")
        }
        XCTAssertEqual(table.rows.map { $0.map { String($0.characters) } }, [["Build", "ready", ""]])
        XCTAssertEqual(table.alignments, [.leading, .center, .trailing])
    }

    func testTableStopsBeforeAdjacentCodeFenceAndParagraph() {
        let source = """
        Name | Score
        --- | ---:
        Build | 42
        ```swift
        let raw = "| not a table |"
        ```
        After the table.
        """
        let document = ChatMarkdownParser.parse(source)

        XCTAssertEqual(document.blocks.count, 3)
        guard case .table = document.blocks[0],
              case .code(let language, let code) = document.blocks[1],
              case .paragraph(let paragraph) = document.blocks[2] else {
            return XCTFail("Expected table, adjacent code fence, and paragraph")
        }
        XCTAssertEqual(language, "swift")
        XCTAssertEqual(code, "let raw = \"| not a table |\"")
        XCTAssertEqual(String(paragraph.characters), "After the table.")
    }

    func testTableAfterParagraphAndFencedCodeWithPipeKeepTheirOwnBlocks() {
        let source = """
        Before the table.
        Name | Status
        --- | ---
        Build | ready
        ```swift | note
        let raw = "| remains code |"
        ```
        """
        let document = ChatMarkdownParser.parse(source)

        XCTAssertEqual(document.blocks.count, 3)
        guard case .paragraph(let paragraph) = document.blocks[0],
              case .table(let table) = document.blocks[1],
              case .code(let language, let code) = document.blocks[2] else {
            return XCTFail("Expected paragraph, table, then fenced code")
        }
        XCTAssertEqual(String(paragraph.characters), "Before the table.")
        XCTAssertEqual(table.rows.map { $0.map { String($0.characters) } }, [["Build", "ready"]])
        XCTAssertEqual(language, "swift | note")
        XCTAssertEqual(code, "let raw = \"| remains code |\"")
    }

    private func assertParagraphFallback(_ source: String, _ message: String) {
        let document = ChatMarkdownParser.parse(source)
        XCTAssertEqual(document.visibleText, source, message)
        XCTAssertEqual(document.blocks.count, 1, message)
        guard case .paragraph = document.blocks.first else {
            return XCTFail(message)
        }
    }

    func testScrollSignalChangesForDurableStreamingAndErrorPresenceRevisions() {
        let empty = ChatTranscriptScrollSignal(
            transcriptRevision: 0, streamingRevision: 0, hasError: false
        )
        let user = ChatTranscriptScrollSignal(
            transcriptRevision: 1, streamingRevision: 0, hasError: false
        )
        let delta = ChatTranscriptScrollSignal(
            transcriptRevision: 1, streamingRevision: 1, hasError: false
        )
        let completion = ChatTranscriptScrollSignal(
            transcriptRevision: 2, streamingRevision: 2, hasError: false
        )
        let failure = ChatTranscriptScrollSignal(
            transcriptRevision: 1, streamingRevision: 0, hasError: true
        )

        XCTAssertNotEqual(empty, user)
        XCTAssertNotEqual(user, delta)
        XCTAssertNotEqual(delta, completion)
        XCTAssertNotEqual(user, failure)
    }

    func testHostileLinkSchemesRemainInertVisibleLabels() throws {
        let document = ChatMarkdownParser.parse(
            "[Local file](file:///etc/passwd), [custom action](fusion-tool://run?command=erase), " +
            "and [credential URL](https://user:secret@example.com/private)"
        )
        guard case .paragraph(let paragraph) = document.blocks.first else {
            return XCTFail("Expected paragraph")
        }
        XCTAssertEqual(String(paragraph.characters), "Local file, custom action, and credential URL")
        XCTAssertFalse(paragraph.runs.contains(where: { $0.link != nil }))
    }

    func testFollowPolicyStopsWhenUserMovesAwayFromLatest() {
        XCTAssertTrue(ChatTranscriptFollowPolicy.isNearLatest(bottomPosition: 675, viewportHeight: 600))
        XCTAssertFalse(ChatTranscriptFollowPolicy.isNearLatest(bottomPosition: 681, viewportHeight: 600))
        XCTAssertFalse(ChatTranscriptFollowPolicy.isNearLatest(bottomPosition: 0, viewportHeight: 0))
    }

    func testNativeScrollerMetricsRecognizePhysicalBottom() {
        XCTAssertFalse(ChatScrollPositionMetrics.isNearLatest(
            verticalScrollerValue: 0.5, documentHeight: 2_000, viewportHeight: 600
        ))
        XCTAssertTrue(ChatScrollPositionMetrics.isNearLatest(
            verticalScrollerValue: 1, documentHeight: 2_000, viewportHeight: 600
        ))
        XCTAssertTrue(ChatScrollPositionMetrics.isNearLatest(
            verticalScrollerValue: 0, documentHeight: 500, viewportHeight: 600
        ))
    }

    func testScrollInputClassifierIgnoresHorizontalAndDownwardAtLatest() {
        XCTAssertEqual(
            ChatScrollInputClassifier.wheel(horizontal: 9, vertical: 0),
            .none
        )
        XCTAssertEqual(
            ChatScrollInputClassifier.wheel(horizontal: 9, vertical: 2),
            .none,
            "A horizontal code-block gesture must not pin the transcript"
        )
        XCTAssertEqual(
            ChatScrollInputClassifier.wheel(horizontal: 0, vertical: 0),
            .none
        )
        XCTAssertEqual(
            ChatScrollInputClassifier.wheel(horizontal: 0, vertical: 3),
            .awayFromLatest
        )
        let downward = ChatScrollInputClassifier.wheel(horizontal: 0, vertical: -3)
        XCTAssertEqual(downward, .towardLatest)
        XCTAssertFalse(ChatScrollInputClassifier.shouldBegin(downward, isNearLatest: true))
        XCTAssertTrue(ChatScrollInputClassifier.shouldBegin(downward, isNearLatest: false))
    }

    func testKeyboardAndScrollbarClassificationCoversDepartureBeforeDispatch() {
        XCTAssertEqual(ChatScrollInputClassifier.keyboard(keyCode: 116), .awayFromLatest)
        XCTAssertEqual(ChatScrollInputClassifier.keyboard(keyCode: 126), .awayFromLatest)
        XCTAssertEqual(ChatScrollInputClassifier.keyboard(keyCode: 121), .towardLatest)
        XCTAssertEqual(ChatScrollInputClassifier.keyboard(keyCode: 49), .towardLatest)
        XCTAssertEqual(ChatScrollInputClassifier.keyboard(keyCode: 49, shift: true), .awayFromLatest)
        XCTAssertEqual(ChatScrollInputClassifier.keyboard(keyCode: 0), .none)
        XCTAssertEqual(ChatScrollInputClassifier.keyboard(keyCode: 126, command: true), .none)

        XCTAssertEqual(ChatScrollInputClassifier.scrollbar(.decrement), .awayFromLatest)
        XCTAssertEqual(ChatScrollInputClassifier.scrollbar(.knob), .awayFromLatest)
        let increment = ChatScrollInputClassifier.scrollbar(.increment)
        XCTAssertEqual(increment, .towardLatest)
        XCTAssertFalse(ChatScrollInputClassifier.shouldBegin(increment, isNearLatest: true))
        XCTAssertTrue(ChatScrollInputClassifier.shouldBegin(increment, isNearLatest: false))
    }

    func testKeyboardAndScrollbarDepartureInvalidateQueuedScrollBeforeDispatch() throws {
        let first = ChatTranscriptScrollSignal(
            transcriptRevision: 1, streamingRevision: 1, hasError: false
        )

        for intent in [
            ChatScrollInputClassifier.keyboard(keyCode: 116),
            ChatScrollInputClassifier.scrollbar(.knob),
        ] {
            var controller = ChatTranscriptFollowController()
            let queued = try XCTUnwrap(controller.observeContent(first))
            XCTAssertTrue(ChatScrollInputClassifier.shouldBegin(intent, isNearLatest: true))
            controller.beginUserScroll(bottomPosition: 600, viewportHeight: 600)
            XCTAssertFalse(controller.consume(queued))
        }
    }

    func testRepeatedDeltasKeepFollowingRegardlessOfGeometryCallbackOrder() throws {
        let initial = ChatTranscriptScrollSignal(
            transcriptRevision: 1, streamingRevision: 0, hasError: false
        )
        let firstDelta = ChatTranscriptScrollSignal(
            transcriptRevision: 1, streamingRevision: 1, hasError: false
        )
        let secondDelta = ChatTranscriptScrollSignal(
            transcriptRevision: 1, streamingRevision: 2, hasError: false
        )
        var controller = ChatTranscriptFollowController()

        let initialRequest = try XCTUnwrap(controller.observeContent(initial))
        XCTAssertTrue(controller.consume(initialRequest))
        XCTAssertNil(controller.observeGeometry(
            bottomPosition: 600, viewportHeight: 600, signal: initial
        ))

        // Geometry wins the first-delta race and sees a distant bottom caused
        // by growth. It still requests the follow and does not infer user intent.
        let geometryRequest = try XCTUnwrap(controller.observeGeometry(
            bottomPosition: 700, viewportHeight: 600, signal: firstDelta
        ))
        XCTAssertTrue(controller.isFollowing)
        XCTAssertNil(controller.observeContent(firstDelta))
        XCTAssertTrue(controller.consume(geometryRequest))

        // Another delta may arrive before that scroll settles.
        let secondRequest = try XCTUnwrap(controller.observeContent(secondDelta))
        XCTAssertTrue(controller.isFollowing)
        XCTAssertTrue(controller.consume(secondRequest))
        XCTAssertNil(controller.observeGeometry(
            bottomPosition: 730, viewportHeight: 600, signal: secondDelta
        ))
        XCTAssertTrue(controller.isFollowing)
        XCTAssertNil(controller.observeGeometry(
            bottomPosition: 600, viewportHeight: 600, signal: secondDelta
        ))
        XCTAssertTrue(controller.isFollowing)

        // Without admitted user input, same-signal distant geometry remains
        // ambiguous: it can be caused by content growing before the next
        // Observation revision is published.
        XCTAssertNil(controller.observeGeometry(
            bottomPosition: 900, viewportHeight: 600, signal: secondDelta
        ))
        XCTAssertTrue(controller.isFollowing)
    }

    func testExplicitUserScrollCancelsQueuedDeltaAndBlocksContinuingDeltasUntilReturn() throws {
        let firstDelta = ChatTranscriptScrollSignal(
            transcriptRevision: 1, streamingRevision: 1, hasError: false
        )
        let secondDelta = ChatTranscriptScrollSignal(
            transcriptRevision: 1, streamingRevision: 2, hasError: false
        )
        var controller = ChatTranscriptFollowController()

        // A delta queues a programmatic scroll, but explicit input arrives
        // before the main-queue scroll closure consumes it.
        let queued = try XCTUnwrap(controller.observeContent(firstDelta))
        controller.beginUserScroll(bottomPosition: 600, viewportHeight: 600)
        XCTAssertFalse(controller.consume(queued))
        XCTAssertFalse(controller.isFollowing)

        // Geometry and continuing deltas cannot override the admitted gesture.
        XCTAssertNil(controller.observeGeometry(
            bottomPosition: 850, viewportHeight: 600, signal: firstDelta
        ))
        XCTAssertNil(controller.observeContent(secondDelta))
        XCTAssertNil(controller.observeGeometry(
            bottomPosition: 900, viewportHeight: 600, signal: secondDelta
        ))
        controller.endUserScroll()
        XCTAssertFalse(controller.isFollowing)

        // The visible Return to Latest action is the explicit re-admission.
        let returnRequest = controller.returnToLatest()
        XCTAssertTrue(controller.consume(returnRequest))
        XCTAssertNil(controller.observeGeometry(
            bottomPosition: 600, viewportHeight: 600, signal: secondDelta
        ))
        XCTAssertTrue(controller.isFollowing)
    }

    func testLaterContentCoalescesOlderQueuedScrollWithoutUserInput() throws {
        let first = ChatTranscriptScrollSignal(
            transcriptRevision: 1, streamingRevision: 1, hasError: false
        )
        let second = ChatTranscriptScrollSignal(
            transcriptRevision: 1, streamingRevision: 2, hasError: false
        )
        var controller = ChatTranscriptFollowController()

        let old = try XCTUnwrap(controller.observeContent(first))
        let latest = try XCTUnwrap(controller.observeContent(second))
        XCTAssertFalse(controller.consume(old))
        XCTAssertTrue(controller.consume(latest))
    }

    func testDownwardGestureAtLatestDoesNotDisableFollowing() throws {
        let signal = ChatTranscriptScrollSignal(
            transcriptRevision: 1, streamingRevision: 1, hasError: false
        )
        var controller = ChatTranscriptFollowController()

        let initial = try XCTUnwrap(controller.observeContent(signal))
        XCTAssertTrue(controller.consume(initial))
        XCTAssertNil(controller.observeGeometry(
            bottomPosition: 600, viewportHeight: 600, signal: signal
        ))

        let intent = ChatScrollInputClassifier.wheel(horizontal: 0, vertical: -4)
        XCTAssertFalse(ChatScrollInputClassifier.shouldBegin(intent, isNearLatest: true))
        XCTAssertTrue(controller.isFollowing)
    }

    func testManualScrollBackToBottomResumesFollowingAfterGestureSettles() throws {
        let first = ChatTranscriptScrollSignal(
            transcriptRevision: 1, streamingRevision: 1, hasError: false
        )
        let second = ChatTranscriptScrollSignal(
            transcriptRevision: 1, streamingRevision: 2, hasError: false
        )
        var controller = ChatTranscriptFollowController()

        _ = controller.observeContent(first)
        controller.beginUserScroll(bottomPosition: 900, viewportHeight: 600)
        controller.endUserScroll()
        XCTAssertFalse(controller.isFollowing)
        controller.observePhysicalScrollPosition(isNearLatest: true)
        XCTAssertTrue(controller.isFollowing)

        let continuingDelta = try XCTUnwrap(controller.observeContent(second))
        XCTAssertTrue(controller.consume(continuingDelta))
    }

    func testNativeFarReportsFromRepeatedContentGrowthDoNotDisableFollowing() throws {
        var controller = ChatTranscriptFollowController()
        let initial = ChatTranscriptScrollSignal(
            transcriptRevision: 1, streamingRevision: 0, hasError: false
        )
        let initialRequest = try XCTUnwrap(controller.observeContent(initial))
        XCTAssertTrue(controller.consume(initialRequest))
        controller.observePhysicalScrollPosition(isNearLatest: true)
        var settledSignal = initial

        for revision in 1...1_000 {
            // Native bounds and SwiftUI preference geometry can both report
            // first, while the old signal is still current, after the text has
            // already increased the document height. Neither false report is
            // permission to pin without admitted user input.
            controller.observePhysicalScrollPosition(isNearLatest: false)
            XCTAssertTrue(controller.isFollowing)
            XCTAssertNil(controller.observeGeometry(
                bottomPosition: 900,
                viewportHeight: 600,
                signal: settledSignal
            ))
            XCTAssertTrue(controller.isFollowing)

            let signal = ChatTranscriptScrollSignal(
                transcriptRevision: 1,
                streamingRevision: UInt64(revision),
                hasError: false
            )
            let request = try XCTUnwrap(controller.observeContent(signal))
            XCTAssertTrue(controller.consume(request))
            XCTAssertNil(controller.observeGeometry(
                bottomPosition: 900,
                viewportHeight: 600,
                signal: signal
            ))
            XCTAssertTrue(controller.isFollowing)
            controller.observePhysicalScrollPosition(isNearLatest: false)
            XCTAssertTrue(controller.isFollowing)
            controller.observePhysicalScrollPosition(isNearLatest: true)
            XCTAssertNil(controller.observeGeometry(
                bottomPosition: 600,
                viewportHeight: 600,
                signal: signal
            ))
            settledSignal = signal
        }
    }

    func testAdmittedManualAwayPinsButNativeBottomAlwaysReadmits() {
        var controller = ChatTranscriptFollowController()
        controller.beginUserScroll(bottomPosition: 600, viewportHeight: 600)
        controller.observePhysicalScrollPosition(isNearLatest: false)
        controller.endUserScroll()
        XCTAssertFalse(controller.isFollowing)

        controller.observePhysicalScrollPosition(isNearLatest: true)
        XCTAssertTrue(controller.isFollowing)
    }

    @MainActor
    func testAppKitScrollBoundarySelectsOnlyNestedVerticalTranscriptAndCleansUp() async throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 500),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        let root = NSView(frame: window.contentView!.bounds)
        window.contentView = root

        // Production shape: a window-wide horizontal pane canvas contains the
        // chat pane's vertical transcript, whose Markdown may itself contain a
        // nested horizontal code scroller.
        let outer = NSScrollView(frame: root.bounds)
        outer.hasHorizontalScroller = true
        outer.hasVerticalScroller = false
        let paneHost = FlippedChatDocumentView(
            frame: NSRect(x: 0, y: 0, width: 900, height: 500)
        )
        outer.documentView = paneHost
        root.addSubview(outer)

        let transcript = makeVerticalTranscript(
            frame: NSRect(x: 20, y: 50, width: 560, height: 380)
        )
        paneHost.addSubview(transcript)
        let nestedCode = NSScrollView(frame: NSRect(x: 30, y: 200, width: 480, height: 90))
        nestedCode.hasHorizontalScroller = true
        nestedCode.hasVerticalScroller = false
        nestedCode.documentView = FlippedChatDocumentView(
            frame: NSRect(x: 0, y: 0, width: 1_200, height: 80)
        )
        transcript.documentView?.addSubview(nestedCode)

        let marker = ChatScrollIntentMonitor.MarkerView(frame: transcript.frame)
        paneHost.addSubview(marker)
        var positions: [Bool] = []
        var controller = ChatTranscriptFollowController()
        controller.beginUserScroll(bottomPosition: 900, viewportHeight: 600)
        controller.endUserScroll()
        XCTAssertFalse(controller.isFollowing)

        let coordinator = ChatScrollIntentMonitor.Coordinator(
            isNearLatest: false,
            onUserScrollBegan: {},
            onUserScrollEnded: {},
            onScrollPositionChanged: {
                positions.append($0)
                controller.observePhysicalScrollPosition(isNearLatest: $0)
            }
        )
        coordinator.attach(marker)
        coordinator.bindTranscriptScrollViewIfNeeded()

        transcript.contentView.scroll(to: NSPoint(x: 0, y: 500))
        transcript.reflectScrolledClipView(transcript.contentView)
        coordinator.reportBoundScrollPosition()
        XCTAssertEqual(positions.last, false)
        XCTAssertFalse(controller.isFollowing)
        try await Task.sleep(for: .milliseconds(40))

        let countBeforeUnrelatedChanges = positions.count
        NotificationCenter.default.post(
            name: NSView.boundsDidChangeNotification, object: outer.contentView
        )
        NotificationCenter.default.post(
            name: NSView.boundsDidChangeNotification, object: nestedCode.contentView
        )
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(
            positions.count, countBeforeUnrelatedChanges,
            "Outer and nested horizontal scrollers must not drive transcript follow state"
        )

        // AX scrollbar movement ultimately changes the transcript clip-view
        // bounds. Use the native notification path rather than invoking the
        // controller or report callback directly.
        scrollToBottom(transcript)
        try await eventually { positions.last == true && controller.isFollowing }

        // Replacing the transcript must detach the old bounds observer and
        // bind the new vertical transcript without retaining stale callbacks.
        let replacement = makeVerticalTranscript(frame: transcript.frame)
        transcript.removeFromSuperview()
        paneHost.addSubview(replacement, positioned: .below, relativeTo: marker)
        coordinator.bindTranscriptScrollViewIfNeeded()
        replacement.contentView.scroll(to: NSPoint(x: 0, y: 500))
        replacement.reflectScrolledClipView(replacement.contentView)
        coordinator.reportBoundScrollPosition()
        XCTAssertEqual(positions.last, false)
        try await Task.sleep(for: .milliseconds(40))

        let countBeforeOldTranscriptChange = positions.count
        NotificationCenter.default.post(
            name: NSView.boundsDidChangeNotification, object: transcript.contentView
        )
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(positions.count, countBeforeOldTranscriptChange)

        scrollToBottom(replacement)
        try await eventually { positions.last == true }
        coordinator.detach()

        let countAfterDetach = positions.count
        replacement.contentView.scroll(to: .zero)
        replacement.reflectScrolledClipView(replacement.contentView)
        NotificationCenter.default.post(
            name: NSView.boundsDidChangeNotification, object: replacement.contentView
        )
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(positions.count, countAfterDetach)
    }

    func testInterleavedUserDepartureInvalidatesQueuedScrollUntilExplicitReturn() throws {
        let first = ChatTranscriptScrollSignal(
            transcriptRevision: 1, streamingRevision: 1, hasError: false
        )
        let second = ChatTranscriptScrollSignal(
            transcriptRevision: 1, streamingRevision: 2, hasError: false
        )
        var controller = ChatTranscriptFollowController()

        let queued = try XCTUnwrap(controller.observeContent(first))
        controller.beginUserScroll(bottomPosition: 600, viewportHeight: 600)
        XCTAssertFalse(controller.consume(queued), "User admission wins before queued scroll dispatch")
        XCTAssertNil(controller.observeContent(second), "A continuing delta cannot override the gesture")
        XCTAssertNil(controller.observeGeometry(
            bottomPosition: 910, viewportHeight: 600, signal: second
        ))
        controller.endUserScroll()
        XCTAssertFalse(controller.isFollowing)

        let explicitReturn = controller.returnToLatest()
        XCTAssertTrue(controller.consume(explicitReturn))
        XCTAssertNil(controller.observeGeometry(
            bottomPosition: 600, viewportHeight: 600, signal: second
        ))
        XCTAssertTrue(controller.isFollowing)
    }

    func testConstantSizeSignalTracksTenThousandTransitionsWithoutContentOrIdentifiers() throws {
        XCTAssertEqual(MemoryLayout<ChatTranscriptScrollSignal>.size, 17)
        XCTAssertEqual(MemoryLayout<ChatTranscriptScrollSignal>.stride, 24)
        var controller = ChatTranscriptFollowController()

        for revision in 0..<10_000 {
            let signal = ChatTranscriptScrollSignal(
                transcriptRevision: 1,
                streamingRevision: UInt64(revision),
                hasError: false
            )
            let request = try XCTUnwrap(controller.observeContent(signal))
            XCTAssertTrue(controller.consume(request))
        }
    }

    @MainActor
    func testContentRevisionRearmsForSuccessiveStreamingMutations() async throws {
        let runtime = ChatPresentationRuntimeStub()
        let store = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault
        )
        let initialRevision = store.streamingMessage.revision

        store.draft = "Stream"
        XCTAssertTrue(store.send())
        let request = try await runtime.nextRequest()
        await runtime.emit(.delta("A"), requestID: request.requestID)
        try await eventually { store.streamingResponse == "A" && store.streamingMessage.revision > initialRevision }
        let firstDeltaRevision = store.streamingMessage.revision

        await runtime.emit(.delta("B"), requestID: request.requestID)
        try await eventually { store.streamingResponse == "AB" && store.streamingMessage.revision > firstDeltaRevision }
        store.cancel()
        try await eventually { store.state == .idle }
    }

    @MainActor
    func testStreamingPresentationBatchesDeltasAndPreservesExactStopAndFinalText() async throws {
        let runtime = ChatPresentationRuntimeStub()
        let store = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault
        )
        let initialRevision = store.streamingMessage.revision

        store.draft = "Stream"
        XCTAssertTrue(store.send())
        let request = try await runtime.nextRequest()
        await runtime.emit(.delta("A"), requestID: request.requestID)
        try await eventually {
            store.streamingResponse == "A" && store.displayedStreamingResponse == "A" &&
                store.streamingMessage.revision > initialRevision
        }
        let firstDeltaRevision = store.streamingMessage.revision

        await runtime.emit(.delta("B"), requestID: request.requestID)
        try await eventually { store.streamingResponse == "AB" }
        XCTAssertEqual(store.displayedStreamingResponse, "A", "The next delta waits for one display batch")
        try await eventually { store.displayedStreamingResponse == "AB" && store.streamingMessage.revision > firstDeltaRevision }

        await runtime.emit(.delta("C"), requestID: request.requestID)
        try await eventually { store.streamingResponse == "ABC" }
        store.cancel()
        try await eventually { store.state == .idle }
        XCTAssertEqual(store.streamingResponse, "")
        XCTAssertEqual(store.displayedStreamingResponse, "")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(store.displayedStreamingResponse, "", "A queued batch cannot revive stopped text")

        let completedRuntime = ChatPresentationRuntimeStub()
        let completedStore = NativeChatPaneStore(
            paneID: UUID(), runtime: completedRuntime, provider: .developerDefault
        )
        completedStore.draft = "Complete"
        XCTAssertTrue(completedStore.send())
        let completedRequest = try await completedRuntime.nextRequest()
        await completedRuntime.emit(.delta("First"), requestID: completedRequest.requestID)
        try await eventually { completedStore.displayedStreamingResponse == "First" }
        await completedRuntime.emit(.delta(" and final"), requestID: completedRequest.requestID)
        try await eventually { completedStore.streamingResponse == "First and final" }
        await completedRuntime.emit(
            .completed(text: "First and final", finishReason: "stop", usage: nil),
            requestID: completedRequest.requestID
        )
        try await eventually { completedStore.state == .idle }
        XCTAssertEqual(completedStore.messages.last?.content, "First and final")
        XCTAssertEqual(completedStore.displayedStreamingResponse, "")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(completedStore.displayedStreamingResponse, "", "A queued batch cannot revive final text")
    }

    @MainActor
    private func eventually(
        timeout: Duration = .seconds(2),
        _ condition: @escaping @MainActor () -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !condition() {
            guard clock.now < deadline else { throw ChatPresentationTestError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @MainActor
    private func makeVerticalTranscript(frame: NSRect) -> NSScrollView {
        let scrollView = NSScrollView(frame: frame)
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.documentView = FlippedChatDocumentView(
            frame: NSRect(x: 0, y: 0, width: frame.width - 20, height: 2_000)
        )
        return scrollView
    }

    @MainActor
    private func scrollToBottom(_ scrollView: NSScrollView) {
        let documentHeight = scrollView.documentView?.frame.height ?? 0
        let bottom = max(0, documentHeight - scrollView.contentView.bounds.height)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: bottom))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }
}

private enum ChatPresentationTestError: Error { case timedOut }

private final class FlippedChatDocumentView: NSView {
    override var isFlipped: Bool { true }
}

private actor ChatPresentationRuntimeStub: LegacyPreparedTestRuntime {
    private var requests: [NativeRuntimeGenerateRequest] = []
    private var streams: [String: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation] = [:]

    nonisolated func events(
        for request: NativeRuntimeGenerateRequest
    ) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in
            Task { await self.register(request, continuation: continuation) }
        }
    }

    func cancel(requestID: String) {
        streams.removeValue(forKey: requestID)?.finish(throwing: NativeRuntimeError.cancelled)
    }

    func emit(_ event: NativeRuntimeEvent, requestID: String) {
        streams[requestID]?.yield(event)
    }

    func nextRequest() async throws -> NativeRuntimeGenerateRequest {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while requests.isEmpty {
            guard clock.now < deadline else { throw ChatPresentationTestError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
        return requests[0]
    }

    private func register(
        _ request: NativeRuntimeGenerateRequest,
        continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation
    ) {
        requests.append(request)
        streams[request.requestID] = continuation
    }
}
