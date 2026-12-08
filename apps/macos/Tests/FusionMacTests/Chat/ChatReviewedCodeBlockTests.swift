import Foundation
import XCTest
@testable import FusionMac

final class ChatReviewedCodeBlockTests: XCTestCase {
    @MainActor
    func testActionsAreGatedUntilTheWholeReplyCompletes() {
        let code = "```sh\necho fixture\n```"
        XCTAssertFalse(ChatMessageContentView(source: code, isStreaming: true).permitsCodeActions)
        XCTAssertFalse(ChatMessageContentView(source: String(repeating: code, count: 8_192),
            isStreaming: true).permitsCodeActions)
        XCTAssertTrue(ChatMessageContentView(source: code, isStreaming: false).permitsCodeActions)
    }

    func testExplicitFenceAndImmediatelyPrecedingPathSurviveParsing() {
        let document = ChatMarkdownParser.parse("""
        ```swift path=src/main.swift
        print("fixture")
        ```
        Replace `docs/guide.md`:
        ```markdown
        Fixture
        ```
        """)
        XCTAssertEqual(document.codePaths, [0: "src/main.swift", 2: "docs/guide.md"])
        XCTAssertEqual(document.blocks[0], .code(language: "swift", content: "print(\"fixture\")"))
    }

    func testUnsafePathsNeverPrefill() {
        for path in ["/etc/passwd", "../outside", "dir/../outside", ".git/config", "src/.Git/config",
                     "dir\\outside", "dir//file", "dir/./file"] {
            XCTAssertNil(ChatReviewedCodeBlock.fence("swift path=" + path).path, path)
            XCTAssertNil(ChatReviewedCodeBlock.precedingPath("Replace `\(path)`:"), path)
        }
    }

    func testPickerDoesNotAcceptSiblingsOrRootItself() throws {
        let root = URL(fileURLWithPath: "/fixture/approved", isDirectory: true)
        let inside = root.appendingPathComponent("src/main.swift")
        XCTAssertEqual(try ChatReviewedCodeBlock.pickedPath(inside, root: root).checkpointDisplayPath, "src/main.swift")
        for path in ["/fixture/approved", "/fixture/approved-other/file", "/outside/file", "/fixture/approved/.git/index"] {
            XCTAssertThrowsError(try ChatReviewedCodeBlock.pickedPath(URL(fileURLWithPath: path), root: root), path)
        }
    }
}
