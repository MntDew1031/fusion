import Foundation
import XCTest
@testable import FusionCore

final class GitHeadTreeEntryTests: XCTestCase {
    private let oid = "0123456789abcdef0123456789abcdef01234567"
    private let path = Data("folder/file.txt".utf8)

    func testOrdinaryAndExecutableRecordsDecodeExactIndexCompatibleValues() throws {
        let expectedOID = Data([0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef,
                                0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef,
                                0x01, 0x23, 0x45, 0x67])
        for (wireMode, mode) in [("100644", UInt32(0o100644)), ("100755", UInt32(0o100755))] {
            let entry = try XCTUnwrap(GitHeadTreeEntry.parse(record(mode: wireMode), expectedPath: path))
            XCTAssertEqual(entry.rawPath, path)
            XCTAssertEqual(entry.mode, mode)
            XCTAssertEqual(entry.objectID, expectedOID)
        }
        let upper = try GitHeadTreeEntry.parse(record(objectID: oid.uppercased()), expectedPath: path)
        XCTAssertEqual(upper?.objectID, expectedOID)
    }

    func testEmptyOutputIsAbsentButTruncatedOrEmptyRecordIsNot() throws {
        XCTAssertNil(try GitHeadTreeEntry.parse(Data(), expectedPath: path))
        rejects(Data([0]), .malformed)
        rejects(Data(record().dropLast()), .malformed)
        rejects(Data("100644 blob ".utf8), .malformed)
        rejects(Data("\t\0".utf8), .malformed)
    }

    func testFirstTabOnlyPreservesRawTabsNewlinesAndCommandLikePathBytes() throws {
        for name in ["-leading", "comma,name", "dir/a\tb\nc", "\t\n", "literal\\t", ":(glob)*"] {
            let raw = Data(name.utf8)
            let entry = try XCTUnwrap(GitHeadTreeEntry.parse(record(rawPath: raw), expectedPath: raw))
            XCTAssertEqual(entry.rawPath, raw)
        }
        // Pure parser fixture: does not claim these bytes can be passed through
        // a Swift String argv or created on the current filesystem.
        let nonUTF8 = Data([0x64, 0x2f, 0xff, 0x09, 0x0a])
        let parsed = try GitHeadTreeEntry.parse(record(rawPath: nonUTF8), expectedPath: nonUTF8)
        XCTAssertEqual(parsed?.rawPath, nonUTF8)
    }

    func testPathComparisonIsByteExactNotUnicodeOrDisplayEquivalence() throws {
        let composed = Data("caf\u{e9}".utf8), decomposed = Data("cafe\u{301}".utf8)
        rejects(record(rawPath: composed), .malformed, expectedPath: decomposed)
        rejects(record(rawPath: Data("Folder/file.txt".utf8)), .malformed)
        rejects(record(rawPath: Data("folder/file.txt\n".utf8)), .malformed)
        rejects(record(rawPath: Data("\"folder/file.txt\"".utf8)), .malformed)
    }

    func testMultipleRecordsAndEmbeddedNULCannotBeAnAbsentOrSingleEntry() {
        rejects(record() + record(), .malformed)
        rejects(record() + Data([0]), .malformed)
        rejects(record() + Data("trailing".utf8), .malformed)
        let embedded = Data("folder\0/file.txt".utf8)
        rejects(record(rawPath: embedded), .malformed)
        rejects(Data(), .malformed, expectedPath: embedded)
        rejects(Data(), .malformed, expectedPath: Data())
    }

    func testExpectedPathComponentsAreValidatedEvenWhenOutputIsAbsent() {
        for name in ["/absolute", "trailing/", "empty//component", ".", "..", ".git", ".GIT",
                     "dir/./file", "dir/../file", "dir/.gIt/config"] {
            let raw = Data(name.utf8)
            rejects(Data(), .malformed, expectedPath: raw)
            rejects(record(rawPath: raw), .malformed, expectedPath: raw)
        }
        let valid = Data("dir/.../.gitignore".utf8)
        XCTAssertNoThrow(try GitHeadTreeEntry.parse(record(rawPath: valid), expectedPath: valid))
    }

    func testUnsupportedTreeSymlinkGitlinkAndTypeModePairsAreRefused() {
        for (mode, type) in [("040000", "tree"), ("120000", "blob"), ("160000", "commit"),
                             ("100600", "blob"), ("100644", "tree"), ("100755", "TREE")] {
            let wire = record(mode: mode, type: type)
            // commit is longer than the fixed blob/tree field: strict framing
            // rejects it before the unsupported entry classification.
            rejects(wire, type == "commit" ? .malformed : .unsupported)
        }
    }

    func testMetadataMustUseExactSpacesModeWidthAndDefaultFormat() {
        for metadata in ["100644  blob " + oid, "100644\tblob " + oid,
                         "100644 blob  " + oid, "0100644 blob " + oid,
                         "100644 blob " + oid + " 1", "100644 " + oid + " 1",
                         "100644 blob " + oid + " 123", "100644\nblob " + oid] {
            rejects(Data(metadata.utf8) + Data([9]) + path + Data([0]), .malformed)
        }
    }

    func testObjectIDMustBeFortyHexAndNonzero() {
        for invalid in [String(oid.dropLast()), oid + "0", String(repeating: "g", count: 40),
                        "-" + String(oid.dropFirst()), String(repeating: "0", count: 40),
                        String(repeating: "1", count: 64)] {
            rejects(record(objectID: invalid), .malformed)
        }
        var nonASCII = record()
        nonASCII[12] = 0xff
        rejects(nonASCII, .malformed)
    }

    func testEveryProperNonemptyPrefixOfValidRecordIsRejectedWithoutIndexTrap() {
        let valid = record()
        for count in 1..<valid.count { rejects(Data(valid.prefix(count)), .malformed) }
        for count in 0..<52 {
            rejects(Data(repeating: 32, count: count) + Data([9, 0]), .malformed)
        }
    }

    func testExactBoundsIncludeMetadataAndExpectedPathEvenForAbsence() throws {
        let maximumPath = Data(repeating: 97, count: GitHeadTreeEntry.maximumPathBytes)
        let wire = record(rawPath: maximumPath)
        XCTAssertEqual(wire.count, GitHeadTreeEntry.maximumBytes)
        XCTAssertEqual(try GitHeadTreeEntry.parse(wire, expectedPath: maximumPath)?.rawPath, maximumPath)
        let oversized = maximumPath + Data([97])
        rejects(record(rawPath: oversized), .tooLarge, expectedPath: oversized)
        rejects(Data(), .tooLarge, expectedPath: oversized)
        rejects(wire + Data([0]), .tooLarge, expectedPath: maximumPath)
    }

    func testNonzeroBasedDataSlicesPreserveExactRecordAndExpectedPath() throws {
        let padded = Data([255, 254]) + record()
        let sliced = padded.dropFirst(2)
        XCTAssertEqual(sliced.startIndex, 2)
        let paddedPath = Data([255]) + path
        let entry = try XCTUnwrap(GitHeadTreeEntry.parse(sliced, expectedPath: paddedPath.dropFirst()))
        XCTAssertEqual(entry.rawPath, path)
        XCTAssertEqual(entry.mode, 0o100644)
    }

    private func record(mode: String = "100644", type: String = "blob", objectID: String? = nil, rawPath: Data? = nil) -> Data {
        Data((mode + " " + type + " " + (objectID ?? oid) + "\t").utf8) + (rawPath ?? path) + Data([0])
    }
    private func rejects(_ data: Data, _ expected: GitHeadTreeEntry.Rejection, expectedPath: Data? = nil,
                         file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try GitHeadTreeEntry.parse(data, expectedPath: expectedPath ?? path), file: file, line: line) {
            XCTAssertEqual($0 as? GitHeadTreeEntry.Rejection, expected, file: file, line: line)
        }
    }
}
