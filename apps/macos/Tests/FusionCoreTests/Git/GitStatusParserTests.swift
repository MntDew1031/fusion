import Foundation
import XCTest
@testable import FusionCore

final class GitStatusParserTests: XCTestCase {
    private let zero = String(repeating: "0", count: 40)
    private let fixtureOID = String(repeating: "a", count: 40)
    private var headers: String { "# branch.oid \(fixtureOID)\0# branch.head main\0" }
    private func parse(_ entries: String) throws -> GitStatusSnapshot { try GitStatusParser.parse(Data((headers + entries).utf8)) }
    private func ordinary(_ path: String, xy: String = "MM") -> String {
        "1 \(xy) N... 100644 100644 100644 \(fixtureOID) \(fixtureOID) \(path)\0"
    }
    // Captured from Apple Git 2.50.1 (Git-155), a newly created disposable repo.
    // Actual `status --porcelain=v2 -z --branch --untracked-files=all --no-renames`.
    func testCapturedAppleGitStatusWithRealByteFilenames() throws {
        let bytes = try XCTUnwrap(Data(base64Encoded: "IyBicmFuY2gub2lkIGZlYjBjZTE3YmI1MzBhNWI3NGNmMjYxMGNjOGE4M2JkNWEzZDcwNzUAIyBicmFuY2guaGVhZCBtYXN0ZXIAMSBNTSBOLi4uIDEwMDY0NCAxMDA2NDQgMTAwNjQ0IGRmOTY3Yjk2YTU3OWU0NWExOGI4MjUxNzMyZDE2ODA0YjJlNTZhNTUgMTlkOWNjODU4NGFjMmM3ZGNmNTdkMjY4MDM3NWU4MGYwOTlkYzQ4MSBzYW1wbGUudHh0AD8gY2Fmw6kAPyBzcGFjZSB0YWIJbGluZQpmaWxlAA=="))
        let parsed = try GitStatusParser.parse(bytes)
        XCTAssertEqual(parsed.entries.count, 3)
        XCTAssertEqual(parsed.entries.first?.kind, .ordinary)
        XCTAssertEqual(parsed.entries.first?.indexStatus, 77)
        XCTAssertEqual(parsed.entries.first?.worktreeStatus, 77)
        XCTAssertEqual(Set(parsed.entries.dropFirst().map(\.path.bytes)),
            Set([Data("space tab\tline\nfile".utf8), Data("café".utf8)]))
    }
    func testUnbornDetachedAndCleanBranchObservations() throws {
        let unborn = try GitStatusParser.parse(Data("# branch.oid (initial)\0# branch.head main\0? new.txt\0".utf8))
        XCTAssertEqual(unborn.head, .unborn); XCTAssertTrue(unborn.hasChanges)
        let detached = try GitStatusParser.parse(Data("# branch.oid \(fixtureOID)\0# branch.head (detached)\0".utf8))
        XCTAssertNil(detached.branch); XCTAssertFalse(detached.hasChanges)
        let clean = try parse("")
        XCTAssertEqual(clean.branch, Data("main".utf8)); XCTAssertEqual(clean.head, .commit(fixtureOID))
        XCTAssertFalse(clean.hasChanges)
    }
    func testStagedUnstagedUntrackedIgnoredAndUpstreamCounts() throws {
        let text = headers + "# branch.upstream origin/main\0# branch.ab +12 -3\0" + ordinary("file.txt") + "? new file\0! ignored/\0"
        let result = try GitStatusParser.parse(Data(text.utf8))
        XCTAssertEqual(result.ahead, 12); XCTAssertEqual(result.behind, 3)
        XCTAssertEqual(result.upstream, Data("origin/main".utf8))
        XCTAssertEqual(result.entries.map(\.kind), [.ordinary, .untracked, .ignored])
        XCTAssertEqual(result.entries[0].indexStatus, 77); XCTAssertEqual(result.entries[0].worktreeStatus, 77)
        XCTAssertFalse(try parse("! ignored/\0").hasChanges)
    }
    func testRenameAndCopyConsumeExactlyOneAdditionalNulRecord() throws {
        let result = try parse("2 R. N... 100644 100644 100644 \(fixtureOID) \(fixtureOID) R100 new name\0old\nname\0" +
            "2 C. N... 100644 100644 100644 \(fixtureOID) \(fixtureOID) C75 copy\0original\0? other\0")
        XCTAssertEqual(result.entries.map(\.kind), [.renamed, .copied, .untracked])
        XCTAssertEqual(result.entries[0].originalPath?.bytes, Data("old\nname".utf8))
        XCTAssertEqual(result.entries[1].similarity, 75)
        XCTAssertThrowsError(try parse("2 R. N... 100644 100644 100644 \(fixtureOID) \(fixtureOID) R100 new\0"))
        XCTAssertThrowsError(try parse("2 M. N... 100644 100644 100644 \(fixtureOID) \(fixtureOID) R100 new\0old\0"))
    }
    func testAllConflictKindsPreserveStageModesAndObjectIDs() throws {
        for xy in ["DD", "AU", "UD", "UA", "DU", "AA", "UU"] {
            let result = try parse("u \(xy) N... 100644 000000 100755 100644 \(fixtureOID) \(zero) \(fixtureOID) conflict\0")
            XCTAssertEqual(result.entries[0].kind, .unmerged)
            XCTAssertEqual(result.entries[0].modes, ["100644", "000000", "100755", "100644"])
            XCTAssertEqual(result.entries[0].objectIDs, [fixtureOID, zero, fixtureOID])
        }
    }
    func testSubmoduleStatesArePreservedAndMalformedBitsRefused() throws {
        let result = try parse("1 .M SCMU 160000 160000 160000 \(fixtureOID) \(fixtureOID) sub\0")
        XCTAssertEqual(result.entries[0].submodule, "SCMU")
        for sub in ["SXYZ", "N.M.", "S..", "SCMUU"] {
            XCTAssertThrowsError(try parse("1 .M \(sub) 160000 160000 160000 \(fixtureOID) \(fixtureOID) sub\0"))
        }
    }
    func testByteIdentityPreservesWhitespaceInvalidUTF8AndCanonicalUnicodeDifferences() throws {
        let paths: [Data] = [Data("space tab\tline\nfile".utf8), Data([0xff, 0xfe]), Data("é".utf8), Data("e\u{301}".utf8)]
        var data = Data(headers.utf8)
        for path in paths { data.append(Data("? ".utf8)); data.append(path); data.append(0) }
        let result = try GitStatusParser.parse(data)
        XCTAssertEqual(result.entries.map(\.path.bytes), paths)
        XCTAssertEqual(Set(result.entries.map(\.path)).count, 4)
        XCTAssertNil(result.entries[1].path.utf8String)
        XCTAssertEqual(result.entries[1].path.displayName, "\\xFF\\xFE")
        XCTAssertFalse(result.entries[0].path.displayName.contains("\n"))
        XCTAssertFalse(result.entries[0].path.displayName.contains("\t"))
        XCTAssertEqual(GitStatusPath.escaped(Data("a\u{202e}b\\c".utf8)), "a\\u{202E}b\\\\c")
    }
    func testTruncatedUnknownDuplicateAndMissingHeadersCannotProduceClean() throws {
        for text in ["", "# branch.oid \(fixtureOID)\0", headers.dropLast().description,
                     headers + "\0", headers + "x unknown\0", headers + "# branch.head again\0",
                     headers + "? a\0? a\0", headers + "? a\0# branch.upstream late\0"] {
            XCTAssertThrowsError(try GitStatusParser.parse(Data(text.utf8)))
        }
    }
    func testUnsafePathsAndInvalidRecordsAreRejectedWithoutPartialResults() throws {
        for path in ["/absolute", "../escape", "a/../b", "./file", "a//b", "", "/"] {
            XCTAssertThrowsError(try parse("? \(path)\0"))
        }
        for entry in [ordinary("directory/"), ordinary("file", xy: "QQ"), ordinary("file", xy: ".."),
                      "1 M N... 100644 100644 100644 \(fixtureOID) \(fixtureOID) file\0",
                      "1 M. N... 100644 100644 100644 bad \(fixtureOID) file\0",
                      "u MM N... 100644 100644 100644 100644 \(fixtureOID) \(fixtureOID) \(fixtureOID) file\0"] {
            XCTAssertThrowsError(try parse(entry))
        }
    }
    func testCountAndSizeLimitsRejectRatherThanTruncate() throws {
        XCTAssertThrowsError(try GitStatusParser.parse(Data(repeating: 0, count: GitStatusParser.maximumBytes + 1))) {
            XCTAssertEqual($0 as? GitStatusParseError, .tooLarge)
        }
        XCTAssertEqual(try parse("? " + String(repeating: "a", count: 4096) + "\0").entries.count, 1)
        XCTAssertThrowsError(try parse("? " + String(repeating: "a", count: 4097) + "\0")) {
            XCTAssertEqual($0 as? GitStatusParseError, .tooLarge)
        }
        let entries = (0..<20_000).map { "? p\($0)\0" }.joined()
        XCTAssertEqual(try parse(entries).entries.count, 20_000)
        XCTAssertThrowsError(try parse(entries + "? overflow\0")) {
            XCTAssertEqual($0 as? GitStatusParseError, .tooLarge)
        }
    }
    func testIntegerOverflowMalformedCountsAndScoreBounds() throws {
        for counts in ["+18446744073709551616 -0", "+1 -", "1 -2", "+1 -2 extra", "+-1 -0"] {
            XCTAssertThrowsError(try GitStatusParser.parse(Data((headers + "# branch.upstream origin/main\0# branch.ab \(counts)\0").utf8)))
        }
        for score in ["R101", "C999999999999999999999999", "R-1", "R", "X10"] {
            XCTAssertThrowsError(try parse("2 R. N... 100644 100644 100644 \(fixtureOID) \(fixtureOID) \(score) new\0old\0"))
        }
    }
}
