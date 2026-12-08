import Foundation
import XCTest
@testable import FusionMac

final class ChatToolSourceLocationTests: XCTestCase {
    private let root = "/Users/test/My Project"

    func testParsesAbsoluteAndRelativeFramesInOrderAndDeduplicates() {
        let output = """
        Traceback (most recent call last):
          File "/Users/test/My Project/tests/test_calc.py", line 17, in test_last_item
          File "source files/calc.py", line 5, in item_at
          File "./source files/calc.py", line 5, in item_at
        IndexError: list index out of range

        """
        let locations = ChatToolSourceLocation.parse(
            output: output, isTruncated: false, commandDirectory: root, projectRootPath: root
        )

        XCTAssertEqual(locations.map(\.reference.relativeComponents), [
            ["tests", "test_calc.py"], ["source files", "calc.py"],
        ])
        XCTAssertEqual(locations.map(\.line), [17, 5])
    }

    func testDotDirectoryAndPercentLiteralPreserveRawIdentity() {
        let output = """
          File "source files/100%2E.txt", line 3, in f
          File "source files/100..txt", line 3, in f
        """
        let locations = ChatToolSourceLocation.parse(
            output: output, isTruncated: false, commandDirectory: ".", projectRootPath: root
        )

        XCTAssertEqual(locations.map(\.reference.relativeComponents), [
            ["source files", "100%2E.txt"], ["source files", "100..txt"],
        ])
        XCTAssertEqual(locations[0].reference.internalURL.absoluteString,
                       "fusion-project-file://reference/source%20files/100%252E.txt")
    }

    func testUnicodeRawIdentityAndProjectBoundary() {
        let decomposed = "Cafe\u{301}"
        let composed = "Caf\u{E9}"
        let output = """
          File "/Users/test/My Project/\(decomposed).py", line 1, in f
          File "/Users/test/My Project/\(composed).py", line 1, in f
          File "/Users/test/My Project Extra/outside.py", line 2, in f
        """
        let locations = ChatToolSourceLocation.parse(
            output: output, isTruncated: false, commandDirectory: root, projectRootPath: root
        )

        XCTAssertEqual(locations.count, 2)
        XCTAssertEqual(locations[0].reference.relativeComponents, ["\(decomposed).py"])
        XCTAssertEqual(locations[1].reference.relativeComponents, ["\(composed).py"])
        XCTAssertNotEqual(locations[0], locations[1])
    }

    func testRejectsMalformedUnsafeAndUnsupportedFrames() {
        let output = [
            "  File \"../secret.py\", line 1, in f",
            "  File \"/Users/test/My Project/../secret.py\", line 1, in f",
            "  File \"https://example.com/file.py\", line 1, in f",
            "  File \"file:secret.py\", line 1, in f",
            "  File \"source files/a\\b.py\", line 1, in f",
            "  File \"source files/a\u{202E}.py\", line 1, in f",
            "  File \"source files/a\u{0001}.py\", line 1, in f",
            "  File \"source files/a.py\", line 0, in f",
            "  File \"source files/a.py\", line 999999999999999999999999, in f",
            "  File \"source files/a.py\", line 2",
            "File \"source files/a.py\", line 2, in f",
            "  File \"source files/a.py\", line 2, in f\u{202E}",
        ].joined(separator: "\n")

        XCTAssertTrue(ChatToolSourceLocation.parse(
            output: output, isTruncated: false, commandDirectory: root, projectRootPath: root
        ).isEmpty)
    }

    func testRejectsUnsafeDirectoryAndTruncatedLastLine() {
        let first = "  File \"source files/a.py\", line 2, in f\n"
        let incomplete = "  File \"source files/b.py\", line 3, in f"
        let completeOnly = ChatToolSourceLocation.parse(
            output: first + incomplete, isTruncated: true,
            commandDirectory: root, projectRootPath: root
        )
        XCTAssertEqual(completeOnly.map(\.line), [2])

        let all = ChatToolSourceLocation.parse(
            output: first + incomplete, isTruncated: false,
            commandDirectory: root, projectRootPath: root
        )
        XCTAssertEqual(all.map(\.line), [2, 3])

        for directory in ["../escape", "/Users/test/My Project Extra", "/Users/test/My Project/../escape"] {
            XCTAssertTrue(ChatToolSourceLocation.parse(
                output: first, isTruncated: false,
                commandDirectory: directory, projectRootPath: root
            ).isEmpty)
        }
    }

    func testRelativeFrameUsesCommandDirectoryAndInvisiblePathsRemainInert() {
        let locations = ChatToolSourceLocation.parse(
            output: "  File \"calc.py\", line 5, in item_at", isTruncated: false,
            commandDirectory: "source files", projectRootPath: root)
        XCTAssertEqual(locations.first?.reference.relativeComponents, ["source files", "calc.py"])
        XCTAssertEqual(locations.first?.line, 5)
        XCTAssertTrue(ChatToolSourceLocation.parse(
            output: "  File \"calc\u{200B}.py\", line 5, in item_at", isTruncated: false,
            commandDirectory: ".", projectRootPath: root).isEmpty)
    }

    func testLimitsResultsToEightDistinctFrames() {
        let output = (1...10).map {
            "  File \"source files/\($0).py\", line \($0), in f"
        }.joined(separator: "\n")
        let locations = ChatToolSourceLocation.parse(
            output: output, isTruncated: false, commandDirectory: root, projectRootPath: root
        )
        XCTAssertEqual(locations.map(\.line), Array(1...8))
    }
}
