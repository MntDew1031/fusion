import AppKit
import XCTest
@testable import FusionMac

final class ChatCodeBlockViewTests: XCTestCase {

    // MARK: - Exact Clipboard Write & Preservation Tests

    @MainActor
    func testExactClipboardWritePreservesAllWhitespaceAndNewlines() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }

        let testCases: [String] = [
            "func hello() {\n    print(\"world\")\n}",
            "   leadingSpaces\n        indentedMore\n   back",
            "\t\tdef python_tabs():\n\t\t\treturn True\n",
            "line 1\n\n\nline 4 with blank lines above\n",
            "trailing spaces on this line   \nand next   ",
            "special chars: <>&\"'{}[]()/\\|!@#$%^&*~`",
            "unicode identifiers: let 🌍 = \"world\" // 🚀",
            "single line no newline",
            "{\n  \"json\": [1, 2, 3],\n  \"nested\": {\"key\": \"val\"}\n}"
        ]

        for sample in testCases {
            let success = ChatCodeBlockView.copy(sample, to: board)
            XCTAssertTrue(success, "Clipboard write must succeed for: \(sample)")

            let written = try XCTUnwrap(board.string(forType: .string))
            XCTAssertEqual(written, sample, "Written clipboard string must exactly match input")
            XCTAssertEqual(Array(written.utf8), Array(sample.utf8), "UTF-8 bytes must match exactly byte-for-byte")
        }
    }

    @MainActor
    func testEmptyContentCopiesCleanly() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }

        let success = ChatCodeBlockView.copy("", to: board)
        XCTAssertTrue(success)
        let written = try XCTUnwrap(board.string(forType: .string))
        XCTAssertEqual(written, "")
    }

    // MARK: - Markdown Fence & Language Exclusion Tests

    @MainActor
    func testCopyFencedCodeBlockOmitsLanguageAndFences() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }

        let markdownSource = """
        Here is some code:

        ```python
        def compute_sum(a, b):
            # Sum two numbers
            return a + b
        ```

        End of message.
        """

        let document = ChatMarkdownParser.parse(markdownSource)
        let codeBlock = try XCTUnwrap(document.blocks.compactMap { block -> (String?, String)? in
            if case .code(let lang, let code) = block {
                return (lang, code)
            }
            return nil
        }.first)

        let (language, codeContent) = codeBlock
        XCTAssertEqual(language, "python")

        // Verify markdown fences and language identifier are completely absent from code content
        XCTAssertFalse(codeContent.contains("```"), "Code content must not contain markdown fences")
        XCTAssertFalse(codeContent.hasPrefix("python"), "Code content must not start with language identifier")

        let expectedCode = """
        def compute_sum(a, b):
            # Sum two numbers
            return a + b
        """
        XCTAssertEqual(codeContent, expectedCode)

        // Verify copying writes only the pure code content
        let success = ChatCodeBlockView.copy(codeContent, to: board)
        XCTAssertTrue(success)

        let written = try XCTUnwrap(board.string(forType: .string))
        XCTAssertEqual(written, expectedCode)
        XCTAssertFalse(written.contains("```"))
        XCTAssertFalse(written.contains("python\n"))
    }

    @MainActor
    func testUnlabelledCodeBlockPreservesContent() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }

        let markdownSource = """
        ```
        echo "hello unlabelled"
        exit 0
        ```
        """

        let document = ChatMarkdownParser.parse(markdownSource)
        guard case .code(let language, let content) = try XCTUnwrap(document.blocks.first) else {
            return XCTFail("Expected code block")
        }

        XCTAssertNil(language)
        XCTAssertEqual(content, "echo \"hello unlabelled\"\nexit 0")

        let success = ChatCodeBlockView.copy(content, to: board)
        XCTAssertTrue(success)
        XCTAssertEqual(board.string(forType: .string), "echo \"hello unlabelled\"\nexit 0")
    }

    // MARK: - Isolated Pasteboard Isolation Tests (Two Unique Boards, Zero .general Access)

    @MainActor
    func testIsolatedPasteboardIsolationUsingTwoUniqueBoards() throws {
        let boardA = NSPasteboard.withUniqueName()
        defer { boardA.releaseGlobally() }

        let boardB = NSPasteboard.withUniqueName()
        defer { boardB.releaseGlobally() }

        let sentinelOnB = "SENTINEL_ON_BOARD_B_\(UUID().uuidString)"
        boardB.clearContents()
        XCTAssertTrue(boardB.setString(sentinelOnB, forType: .string))

        let codeToCopy = "let isolatedSample = 42"
        let success = ChatCodeBlockView.copy(codeToCopy, to: boardA)
        XCTAssertTrue(success)

        // Target board received the new code
        XCTAssertEqual(boardA.string(forType: .string), codeToCopy)

        // Sibling isolated board B was completely unmutated
        XCTAssertEqual(boardB.string(forType: .string), sentinelOnB,
                       "Writing to boardA must NEVER mutate boardB")
    }
}
