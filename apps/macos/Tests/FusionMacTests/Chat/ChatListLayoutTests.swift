import AppKit
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor
final class ChatListLayoutTests: XCTestCase {
    private let first = "Huckleberry Roasters — Known for light roasted coffee, a welcoming room, and carefully prepared drinks. "
        + String(repeating: "The complete description must wrap and remain readable at a narrow chat width. ", count: 5)
        + "FIRST ITEM END"
    private let second = "Another cafe — "
        + String(repeating: "This recommendation also contains a full description rather than a one-line preview. ", count: 4)
        + "SECOND ITEM END"

    func testLongListParserKeepsEveryCharacterBeforeLayout() throws {
        for marker in ["-", "1."] {
            let source = "\(marker) \(first)\n\(marker) \(second)\n\n"
            let stable = String(ChatMarkdownParser.stableStreamingPrefix(source))
            XCTAssertEqual(stable, source)
            for parsed in [ChatMarkdownParser.parse(source), ChatMarkdownParser.parse(stable)] {
                guard case .list(let items) = try XCTUnwrap(parsed.blocks.first) else {
                    return XCTFail("Expected the same list for settled and stable streamed text")
                }
                XCTAssertEqual(items.map { String($0.content.characters) }, [first, second])
                XCTAssertFalse(parsed.visibleText.contains("…"), "The renderer must not replace text with a literal ellipsis")
            }
        }
    }

    func testSettledAndStableStreamedListKeepsFullHeightUnderCompactProposal() async throws {
        _ = NSApplication.shared
        for isStreaming in [false, true] {
            for marker in ["-", "1."] {
                let source = "\(marker) \(first)\n\(marker) \(second)\n\n"
                let controller = NSHostingController(rootView:
                    ChatMessageContentView(source: source, isStreaming: isStreaming)
                        .font(.system(size: 14)))
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 360),
                    styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentViewController = controller
                defer { window.close() }
                controller.view.layoutSubtreeIfNeeded()
                // Let the existing asynchronous Markdown parse reach the list
                // renderer, including a stable block while a reply is streaming.
                try await Task.sleep(for: .milliseconds(100))
                controller.view.layoutSubtreeIfNeeded()
                for width: CGFloat in [260, 520] {
                    let full = controller.sizeThatFits(in: CGSize(width: width, height: 10_000))
                    let compact = controller.sizeThatFits(in: CGSize(width: width, height: 24))
                    let context = "\(isStreaming ? "streamed" : "settled") \(marker) list at \(width)pt"
                    XCTAssertGreaterThan(full.height, 100, context)
                    XCTAssertLessThanOrEqual(full.width, width + 1, context)
                    XCTAssertEqual(compact.height, full.height, accuracy: 1,
                        "\(context): list rows must retain all wrapped lines rather than accepting a height that ellipsizes them")
                }
            }
        }
    }
}
