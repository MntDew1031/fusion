import AppKit
import Observation
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor
final class ChatMessageStreamingTests: XCTestCase {
    func testStreamingProseRendersOpenBoldAndInlineCodeWithoutShowingDelimiters() {
        for source in ["**Sample heading", "**Sample heading** with `inline code"] {
            let expected = source.contains("with") ? "Sample heading with inline code" : "Sample heading"
            let render = ChatMarkdownParser.completedStreamingLinks(in: source)
            XCTAssertEqual(String(render.characters), expected)
            XCTAssertTrue(render.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
            if source.contains("with") {
                XCTAssertTrue(render.runs.contains { $0.inlinePresentationIntent?.contains(.code) == true })
            }
        }
        let literal = "Use \\* literally"
        let render = ChatMarkdownParser.completedStreamingLinks(in: literal)
        XCTAssertEqual(String(render.characters), literal)
    }

    func testCompleteSourceDefinitionsAppearBeforeStreamFinishes() {
        let first = "Read [one][1] and [two][2].\n\n[1]: https://example.test/one\n"
        let incomplete = first + "[2]: https://example.test/tw"
        let stable = String(ChatMarkdownParser.stableStreamingPrefix(incomplete))
        XCTAssertEqual(ChatMarkdownParser.parse(stable).sources.map(\.title), ["one"])
        let second = String(ChatMarkdownParser.stableStreamingPrefix(incomplete + "o\n"))
        XCTAssertEqual(ChatMarkdownParser.parse(second).sources.map(\.title), ["one", "two"])
    }

    func testCRLFChunksPromoteCodeAndTableWithoutLosingRawTail() {
        let chunks = ["```swift\r", "\nlet value = 1\r", "\nprint(value)\r\n",
                      "```\r\n\r\n", "| Name | Status |\r\n| --- | --- |\r\n",
                      "| cafe\u{0301} | 🧪 |\r\n| Pending | incom", "plete |\r\nSummary\r\n"]
        var source = ""
        for (index, chunk) in chunks.enumerated() {
            source += chunk
            let prefix = String(ChatMarkdownParser.stableStreamingPrefix(source))
            let tail = String(source.dropFirst(prefix.count))
            XCTAssertEqual(Array((prefix + tail).utf8), Array(source.utf8))
            if index == 1 || index == 2 {
                guard case .code(let before, let raw) = ChatMarkdownParser.provisionalStreamingTail(tail) else {
                    return XCTFail("A CRLF opening fence must mount provisional code")
                }
                XCTAssertEqual(Array((before + raw).utf8), Array(tail.utf8))
            }
            if index == 3 {
                XCTAssertEqual(Array(prefix.utf8), Array(source.utf8))
                guard case .code(let language, let code)? = ChatMarkdownParser.parse(prefix).blocks.first else {
                    return XCTFail("A closed CRLF fence must become native code")
                }
                XCTAssertEqual(language, "swift")
                XCTAssertEqual(Array(code.utf8), Array("let value = 1\r\nprint(value)".utf8))
            }
            if index >= 4 {
                guard case .table(let document, let remainder) = ChatMarkdownParser.provisionalStreamingTail(tail),
                      case .table(let table)? = document.blocks.last else {
                    return XCTFail("Complete CRLF rows must render as a native table")
                }
                XCTAssertEqual(table.rows.count, index - 4)
                let expected = index == 5 ? "| Pending | incom" : index == 6 ? "Summary\r\n" : ""
                XCTAssertEqual(Array(remainder.utf8), Array(expected.utf8))
            }
        }
        XCTAssertEqual(ChatMarkdownParser.parse(source).blocks.count, 3)
    }

    func testMixedLineEndingsKeepFollowingTableTextExact() {
        for newline in ["\n", "\r\n", "\r"] {
            let table = "| A | B |\(newline)| --- | --- |\r\n| 🧪 | cafe\u{0301} |\(newline)"
            let prose = "Following\r\nunfinished\r"
            guard case .table(let document, let remainder) = ChatMarkdownParser.provisionalStreamingTail(table + prose),
                  case .table(let rendered)? = document.blocks.last else {
                return XCTFail("Mixed Markdown line endings must preserve the completed table")
            }
            XCTAssertEqual(rendered.rows.count, 1)
            XCTAssertEqual(Array(remainder.utf8), Array(prose.utf8))
            XCTAssertEqual(Array((table + remainder).utf8), Array((table + prose).utf8))
        }
    }

    func testCRLFMalformedFencesAndBoundedQuoteFallbackRetainOriginalBytes() {
        let source = "```swift\r\nlet value = **raw\r\n"
        XCTAssertEqual(ChatMarkdownParser.parse(source).blocks, [.plain(source)])
        let quote = ">>>>>>>>> too deep\r\n> Preserve this line"
        XCTAssertEqual(ChatMarkdownParser.parse(quote).blocks, [.plain(quote)])
        let code = "```text\r\nfirst\u{2028}still on the same code line\r\nlast\r\n```"
        guard case .code(_, let content)? = ChatMarkdownParser.parse(code).blocks.first else {
            return XCTFail("CRLF must be recognized without changing code content")
        }
        XCTAssertEqual(Array(content.utf8), Array("first\u{2028}still on the same code line\r\nlast".utf8))
    }

    func testChunkedCodeAndTableKeepUnfinishedSourceVisible() {
        let chunks = [
            "# Result\n\n",
            "```swift",
            "\nlet value = 1\n",
            "print(value)\n",
            "```\n",
            "| Name | Link |\n| --- | --- |\n",
            "| Ready | [Docs](https://example.com) |\n",
            "| Pending | incom",
            "plete |\n",
            "\nDone"
        ]
        var source = ""
        for (index, chunk) in chunks.enumerated() {
            source += chunk
            let prefix = String(ChatMarkdownParser.stableStreamingPrefix(source))
            let remainder = String(source.dropFirst(prefix.count))
            XCTAssertEqual(prefix + remainder, source, "Chunk \(index) must retain exact raw source")
            if index == 1 {
                guard case .literal(let literal) = ChatMarkdownParser.provisionalStreamingTail(remainder) else {
                    return XCTFail("An incomplete opening line stays literal")
                }
                XCTAssertEqual(literal, "```swift")
            }
            if index == 2 || index == 3 {
                guard case .code(let before, let code) = ChatMarkdownParser.provisionalStreamingTail(remainder) else {
                    return XCTFail("An open fence should have a provisional code surface")
                }
                XCTAssertEqual(before, "")
                XCTAssertEqual(code, remainder)
                XCTAssertTrue(code.contains("```swift"), "The unfinished fence marker remains visible")
            }
            if index == 4 {
                XCTAssertTrue(prefix.hasSuffix("```\n"))
                guard case .code(_, let content)? = ChatMarkdownParser.parse(prefix).blocks.last else {
                    return XCTFail("The closed fence becomes a native code block")
                }
                XCTAssertEqual(content, "let value = 1\nprint(value)")
            }
            if (5...8).contains(index) {
                guard case .table(let document, let pending) = ChatMarkdownParser.provisionalStreamingTail(remainder),
                      case .table(let table)? = document.blocks.last else {
                    return XCTFail("Complete table rows should render through the existing parser")
                }
                XCTAssertEqual(table.rows.count, index < 6 ? 0 : index < 8 ? 1 : 2)
                XCTAssertEqual(pending, index == 7 ? "| Pending | incom" : "")
                XCTAssertEqual(table.rows.first?[1].runs.compactMap(\.link),
                               index >= 6 ? [URL(string: "https://example.com")!] : nil)
            }
        }
        XCTAssertEqual(ChatMarkdownParser.parse(source).blocks.count, 4)
    }

    func testMalformedTableAndOversizeStreamRemainLiteral() {
        let malformed = "| A | B |\n| --- | --- |\n| 1 | 2 | overflow |\n"
        guard case .literal(let raw) = ChatMarkdownParser.provisionalStreamingTail(malformed) else {
            return XCTFail("An overflowing row must not silently drop cells")
        }
        XCTAssertEqual(raw, malformed)
        let oversized = "# heading\n\n" + String(repeating: "x", count: ChatMarkdownParser.maximumStreamingBytes)
        XCTAssertFalse(ChatMessageContentView(source: oversized, isStreaming: true).usesStreamingMarkup)
        XCTAssertTrue(ChatMessageContentView(source: "# heading\n\n", isStreaming: true).usesStreamingMarkup)
        XCTAssertFalse(ChatMessageContentView(source: "# heading\n\n", isStreaming: false).usesStreamingMarkup)
    }

    func testCompletedTableStaysRenderedWhenProseLineCompletes() {
        let table = "| A | B |\n| --- | --- |\n| 1 | 2 |\n"
        for prose in ["", "Summ", "Summary\n", "Summary\nmore"] {
            let source = table + prose
            let prefix = String(ChatMarkdownParser.stableStreamingPrefix(source))
            guard case .table(let document, let remainder) = ChatMarkdownParser.provisionalStreamingTail(
                String(source.dropFirst(prefix.count))),
                case .table(let renderedTable)? = document.blocks.last else {
                return XCTFail("The completed table must remain native as following prose grows")
            }
            XCTAssertEqual(renderedTable.rows.map { $0.map { String($0.characters) } }, [["1", "2"]])
            XCTAssertEqual(prefix + table + remainder, source)
            XCTAssertEqual(remainder, prose)
        }
    }

    func testByteChangedSourceOrLifecycleStartsANewParseTask() {
        let composed = ChatMessageContentView.ParseInput(source: "caf\u{00E9}", isStreaming: true,
                                                         allowsProjectFiles: false)
        let decomposed = ChatMessageContentView.ParseInput(source: "cafe\u{0301}", isStreaming: true,
                                                           allowsProjectFiles: false)
        XCTAssertEqual(composed.source, decomposed.source)
        XCTAssertNotEqual(composed, decomposed, "A byte-distinct replacement must cancel stale parsing")
        XCTAssertNotEqual(composed, .init(source: composed.source, isStreaming: false,
                                          allowsProjectFiles: false))
        XCTAssertNotEqual(composed, .init(source: composed.source, isStreaming: true,
                                          allowsProjectFiles: true))
    }

    func testHostedIncompleteCodeAndTableCapture() async throws {
        _ = NSApplication.shared
        let fixtures = [
            ("crlf-code-and-table", "```swift\r\nlet value = 1\r\n```\r\n\r\n| Name | Status |\r\n| --- | --- |\r\n| Build | ready |\r\n| Pending | incom"),
            ("incomplete-code", "```swift\nlet value = 1\nprint(value)"),
            ("incomplete-table", "| Name | Status |\n| --- | --- |\n| Build | ready |\n| Pending | incom"),
            ("table-following-prose", "| Name | Status |\n| --- | --- |\n| Build | ready |\nSummary\n"),
            ("complete-code-and-table", "```swift\nlet value = 1\n```\n\n| Name | Status |\n| --- | --- |\n| Build | ready |\n\nDone"),
            ("oversized-literal", "# heading\n\n" + String(repeating: "x", count: ChatMarkdownParser.maximumStreamingBytes))
        ]
        for (name, source) in fixtures {
            let host = NSHostingView(rootView: ChatMessageContentView(source: source, isStreaming: true)
                .padding(16).frame(width: 360, height: 240, alignment: .topLeading)
                .background(Color(nsColor: .windowBackgroundColor)))
            host.frame = NSRect(x: 0, y: 0, width: 360, height: 240)
            let window = NSWindow(contentRect: host.bounds, styleMask: .borderless,
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            XCTAssertGreaterThan(png.count, 1_000)
            if let captureDirectory = ProcessInfo.processInfo.environment["FUSION_STREAMING_CAPTURE_DIR"] {
                try FileManager.default.createDirectory(atPath: captureDirectory,
                                                        withIntermediateDirectories: true)
                try png.write(to: URL(fileURLWithPath: captureDirectory).appendingPathComponent("\(name).png"))
            }
        }
    }

    func testOneHostedViewSettlesStreamingFinalAndReplacement() async throws {
        _ = NSApplication.shared
        let input = StreamingInput(source: "| A | B |\n| --- | --- |\n| 1 | 2 |\nSummary\n")
        let host = NSHostingView(rootView: StreamingHarness(input: input)
            .frame(width: 400, height: 240, alignment: .topLeading))
        host.frame = NSRect(x: 0, y: 0, width: 400, height: 240)
        let window = NSWindow(contentRect: host.bounds, styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }

        func settle() async throws {
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
        }
        func nativeTableCount() -> Int {
            descendants(host).compactMap { $0 as? NSScrollView }.count
        }

        try await settle()
        XCTAssertEqual(nativeTableCount(), 1, "The streaming table should be a native table view")
        input.isStreaming = false
        try await settle()
        XCTAssertEqual(nativeTableCount(), 1, "Finalization must keep the same completed table")
        input.source = "Replacement **plain** text"
        try await settle()
        XCTAssertEqual(nativeTableCount(), 0, "A replacement source must remove the old table")
    }

    private func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }
}

@MainActor
@Observable
private final class StreamingInput {
    var source: String
    var isStreaming = true

    init(source: String) { self.source = source }
}

private struct StreamingHarness: View {
    let input: StreamingInput

    var body: some View {
        ChatMessageContentView(source: input.source, isStreaming: input.isStreaming)
    }
}
