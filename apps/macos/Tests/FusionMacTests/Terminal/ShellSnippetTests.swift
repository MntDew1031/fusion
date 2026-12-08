import XCTest
@testable import FusionMac

final class ShellSnippetTests: XCTestCase {
    func testAcceptsOnlyBoundedShellLanguagesAndAddsOneSubmitNewline() {
        XCTAssertEqual(ShellSnippet(code: "printf hello", language: "BASH")?.payload, "printf hello\n")
        XCTAssertEqual(ShellSnippet(code: "printf hello\n", language: "sh")?.payload, "printf hello\n")
        for language in ["python", "javascript", "", "bash-session"] {
            XCTAssertNil(ShellSnippet(code: "printf hello", language: language))
        }
        XCTAssertNil(ShellSnippet(code: "printf hello", language: nil))
        XCTAssertNil(ShellSnippet(code: String(repeating: "x", count: 65_536), language: "zsh"))
        XCTAssertNotNil(ShellSnippet(code: String(repeating: "x", count: 65_535), language: "zsh"))
    }

    func testStripsTranscriptPromptsWithoutAdmittingMixedOutput() {
        XCTAssertEqual(ShellSnippet(code: "$ printf one\n> printf two\n% pwd", language: "console")?.payload,
                       "printf one\nprintf two\npwd\n")
        XCTAssertNil(ShellSnippet(code: "$ printf one\none", language: "shell"))
        XCTAssertEqual(ShellSnippet(code: "# keep comment\nprintf hello", language: "sh")?.payload,
                       "# keep comment\nprintf hello\n")
    }

    func testRejectsTerminalControlAndEmptyText() {
        for code in [" \n", "printf x\r", "printf x\u{1b}[201~", "printf x\u{0}"] {
            XCTAssertNil(ShellSnippet(code: code, language: "sh"))
        }
    }

    @MainActor
    func testUnpreparedReviewCannotCreateOrSendToTerminal() async {
        let workspace = WorkspaceStore()
        let panes = workspace.layout.panes
        let review = PreparedShellSnippet(id: UUID(), payload: "printf hello\n", projectPath: "/")
        let admitted = await workspace.runPreparedShellSnippet(review)
        XCTAssertFalse(admitted)
        XCTAssertEqual(workspace.layout.panes, panes)
        XCTAssertEqual(workspace.terminals.occupiedCount, 0)
    }
}
