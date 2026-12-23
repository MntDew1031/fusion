import AppKit
import SwiftUI
import XCTest
@testable import FusionMac

/// A synced Raven reply is untrusted: an attached file can steer what the model writes.
@MainActor final class ChatRavenReplyTests: XCTestCase {
    private func parse(_ source: String) -> ChatMarkdownDocument { ChatMarkdownParser.parse(source, links: .ravenReply) }
    private func parts(_ document: ChatMarkdownDocument) -> [AttributedString] {
        document.blocks.flatMap { block -> [AttributedString] in
            switch block {
            case .heading(_, let text), .paragraph(let text): [text]
            case .list(let items): items.map(\.content)
            case .blockQuote(let quote): quote.lines.map(\.content)
            case .table(let table): table.headers + table.rows.flatMap { $0 }
            default: []
            }
        }
    }
    private func links(_ source: String) -> [URL] { parts(parse(source)).flatMap { $0.runs.compactMap(\.link) } }
    /// What the person reads, including the address added after a link.
    private func shown(_ source: String) -> String {
        parts(parse(source)).map { String(inlineLinkPresentation($0).characters) }.joined(separator: "\n")
    }

    func testMalformedAndUnsafeLinksArePlainText() {
        for source in ["[x](mailto:%FF@b.test)", "[x](mailto:%zz@b.test)", "[x](mailto:)", "[x](mailto:nobody)",
                       "[x](mailto:a%E2%80%AEb@c.test)", "[x](javascript:alert(1))", "[x](data:text/html,hi)",
                       "[x](file:///etc/hosts)", "[x](fusion://open)", "[x](/relative)", "[x](#part)", "[x](//host.test/a)",
                       "[x](https://)", "[x](https://a.test:99999/)", "[x](http://[invalid)", "[x](tel:123)",
                       "[x](https://user:pass@a.test/)", "[x](Sources/main.swift)"] {
            for text in [source, "- " + source, "> " + source, "# " + source, "| a |\n|---|\n| \(source) |"] {
                XCTAssertEqual(links(text), [], text)
                XCTAssertTrue(shown(text).contains("x"), text)
            }
        }
    }

    func testWebAndMailLinksShowWhereTheyGo() {
        XCTAssertEqual(shown("[Guide](https://a.test/x)"), "Guide (a.test)")
        XCTAssertEqual(shown("[https://bank.test](https://evil.test/x)"), "https://bank.test (evil.test)")
        XCTAssertEqual(shown("[Write](mailto:me@a.test?subject=hi)"), "Write (me@a.test)")
        XCTAssertEqual(shown("[me@bank.test](mailto:me@evil.test)"), "me@bank.test (me@evil.test)")
        XCTAssertEqual(shown("[me@a.test](mailto:me@a.test)"), "me@a.test")
        XCTAssertEqual(links("[Guide](https://a.test/x) [Write](mailto:me@a.test)").map(\.absoluteString),
                       ["https://a.test/x", "mailto:me@a.test"])
        // Characters that reverse the text after them cannot disguise the host.
        XCTAssertEqual(shown("[Guide\u{202E}\u{2066}](https://evil.test/)"), "Guide (evil.test)")
    }

    func testPicturesAreTheirDescriptionAndNothingRemoteIsKept() {
        for (source, expected) in [("![A lake](https://img.test/a.png)", "A lake"), ("![](https://img.test/a.png)", "Image"),
                                   ("![a (b)](https://img.test/a_(1).png)", "a (b)"),
                                   ("![A lake](<https://img.test/a b.png> \"title\")", "A lake"),
                                   ("See ![A lake][p]\n\n[p]: https://img.test/a.png", "See A lake")] {
            let document = parse(source)
            XCTAssertEqual(parts(document).map { String($0.characters) }.joined(), expected, source)
            XCTAssertTrue(document.sources.isEmpty, source)
            for part in parts(document) {
                XCTAssertTrue(part.runs.allSatisfy { $0.imageURL == nil && $0.link == nil }, source)
                XCTAssertFalse(String(describing: part).contains("img.test"), source)
            }
        }
        // A picture inside a link keeps only the link, which shows its host.
        XCTAssertEqual(shown("[![Logo](https://img.test/a.png)](https://a.test/)"), "Logo (a.test)")
    }

    func testRawHTMLIsVisibleText() {
        for source in ["<img src=\"https://img.test/c.png\">", "<script>alert(1)</script>", "a <b>b</b>",
                       "<iframe src=\"https://a.test\"></iframe>", "<a href=\"https://a.test\">go</a>"] {
            XCTAssertEqual(shown(source), source)
            XCTAssertEqual(links(source), [], source)
        }
    }

    func testOtherChatsKeepTheirOwnRules() {
        let web = ChatMarkdownParser.parse("![A lake](https://img.test/a.png) [Write](mailto:me@a.test)")
        XCTAssertEqual(parts(web).flatMap { $0.runs.compactMap(\.link) }.map(\.absoluteString), ["https://img.test/a.png"])
    }

    func testUnfinishedMarkdownDoesNotShowItsMarkers() {
        func arriving(_ source: String) -> String { parse(ChatMarkdownParser.settledStreamingTail(source)).visibleText }
        XCTAssertEqual(arriving("Go **slow"), "Go slow")
        XCTAssertEqual(arriving("Use `git st"), "Use git st")
        XCTAssertEqual(arriving("See [the gui"), "See the gui")
        XCTAssertEqual(arriving("See [the guide](https://a.te"), "See the guide")
        XCTAssertEqual(arriving("See ![a lake](https://a.te"), "See a lake")
        XCTAssertEqual(arriving("Plain line\n-"), "Plain line")
        XCTAssertEqual(arriving("Plain line\n\n##"), "Plain line")
        XCTAssertEqual(arriving("Plain line\n\n| Stop | Mi"), "Plain line")
        XCTAssertEqual(arriving("| Stop |\n|---|\n| La"), "Stop\nLa")
        XCTAssertEqual(arriving("```swift\nlet a = 1\n``"), "let a = 1")
        XCTAssertEqual(arriving("5 * 3 and snake_case"), "5 * 3 and snake_case")
    }

    /// Follows the view: finished blocks, then the settled rest. Text already shown never goes away.
    func testAnArrivingReplyOnlyGrowsAndEndsAsItWillStay() {
        func arriving(_ source: String) -> [ChatMarkdownDocument.Block] {
            let stable = String(ChatMarkdownParser.stableStreamingPrefix(source))
            return parse(stable).blocks + parse(ChatMarkdownParser.settledStreamingTail(String(source.dropFirst(stable.count)))).blocks
        }
        let source = "# Plan\n\nWalk **slowly** and see [the guide](https://a.test/x) or `code` here.\n\n- one\n- two *soft*\n\n```swift\nlet a = 1\n```\n\nDone."
        var previous = 0
        for end in source.indices {
            let count = arriving(String(source[...end])).map(\.visibleText).joined().count
            XCTAssertGreaterThanOrEqual(count + 1, previous, "Shrank at \(source[...end].suffix(12))")
            previous = count
        }
        XCTAssertEqual(arriving(source).map(\.visibleText), parse(source).blocks.map(\.visibleText))
    }

    func testHostileMarkdownIsSafe() {
        for source in [String(repeating: "> ", count: 5_000) + "deep", String(repeating: "[", count: 3_000) + "x" + String(repeating: "](https://a.test)", count: 3_000),
                       String(repeating: "**", count: 5_000) + "x", String(repeating: "*a ", count: 5_000),
                       String(repeating: "![", count: 3_000), String(repeating: "<div>", count: 5_000)] {
            XCTAssertFalse(parse(source).blocks.isEmpty)
            _ = parse(ChatMarkdownParser.settledStreamingTail(source))
        }
    }

    /// Draws the reported case for real, both while it arrives and finished.
    func testBadMailLinkDrawsAsText() throws {
        _ = NSApplication.shared
        for streaming in [true, false] {
            let host = NSHostingView(rootView: ChatMessageContentView(source: "[x](mailto:%FF@b.test) ![a](https://img.test/a.png) <img src=x>",
                isStreaming: streaming, isRavenReply: true, onOpenWebLink: { _ in XCTFail("Nothing may open by itself") }).frame(width: 400))
            host.frame = .init(x: 0, y: 0, width: 400, height: 200)
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
        }
    }
}
