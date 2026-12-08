#if !FUSION_HUNK_BASELINE
import Foundation
import XCTest
@testable import FusionCore

final class GitSelectedPatchTests: XCTestCase {
    private let header = "diff --git a/file.txt b/file.txt\nindex 1111111..2222222 100644\n--- a/file.txt\n+++ b/file.txt\n"
    private let first = "@@ -1,2 +1,2 @@\n-old\n+new\n same\n"
    private let second = "@@ -20 +20 @@\n-before\n+after\n\\ No newline at end of file\n"
    func testSelectsExactRawHunkAndDisplayPosition() throws {
        let parsed = try GitSelectedPatch.parse(Data((header + first + second).utf8), expectedPath: Data("file.txt".utf8))
        XCTAssertEqual(parsed.hunks.count, 2)
        XCTAssertEqual(parsed.hunks.map(\.displayLine), [4, 8])
        XCTAssertEqual(parsed.hunks[0].patchBytes, Data((header + first).utf8))
        XCTAssertEqual(parsed.hunks[1].patchBytes, Data((header + second).utf8))
    }
    func testSingleLineInsertionAndDeletionAreCompleteHunks() throws {
        for body in ["@@ -0,0 +1 @@\n+new\n", "@@ -1 +0,0 @@\n-old\n"] {
            let raw = Data((header + body).utf8)
            let patch = try GitSelectedPatch.parse(raw, expectedPath: Data("file.txt".utf8))
            XCTAssertEqual(patch.hunks.map(\.patchBytes), [raw])
        }
    }

    func testRejectsMalformedCountsMultipleFilesAndModeChanges() {
        for patch in [header + first.replacingOccurrences(of: "-1,2", with: "-1,3"),
                      header + first + header + second,
                      header.replacingOccurrences(of: "index ", with: "old mode 100644\nnew mode 100755\nindex ") + first,
                      header + "@@ -18446744073709551616 +1 @@\n-a\n+b\n",
                      header + first + "unexpected\n",
                      header + first + "@@ -1 +1 @@\n-a\n+b\n"] {
            XCTAssertThrowsError(try GitSelectedPatch.parse(Data(patch.utf8), expectedPath: Data("file.txt".utf8)))
        }
        XCTAssertThrowsError(try GitSelectedPatch.parse(Data((header + first).utf8), expectedPath: Data("other.txt".utf8)))
    }
    func testSpacePathRetainsGitHeaderTabSeparators() throws {
        let header = "diff --git a/space name.txt b/space name.txt\nindex 1111111..2222222 100644\n--- a/space name.txt\t\n+++ b/space name.txt\t\n"
        let raw = Data((header + first).utf8)
        XCTAssertEqual(try GitSelectedPatch.parse(raw, expectedPath: Data("space name.txt".utf8)).hunks[0].patchBytes, raw)
    }
    func testQuotedControlPathRoundTripsWithoutBecomingArguments() throws {
        let header = "diff --git \"a/-odd\\tname\\n.txt\" \"b/-odd\\tname\\n.txt\"\nindex 1111111..2222222 100644\n--- \"a/-odd\\tname\\n.txt\"\n+++ \"b/-odd\\tname\\n.txt\"\n"
        let raw = Data((header + first).utf8)
        XCTAssertEqual(try GitSelectedPatch.parse(raw, expectedPath: Data("-odd\tname\n.txt".utf8)).hunks[0].patchBytes, raw)
    }
}
#endif
