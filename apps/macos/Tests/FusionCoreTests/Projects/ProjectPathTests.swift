import Foundation
import XCTest
@testable import FusionCore

final class ProjectPathTests: XCTestCase {
    func testRawBytesNotUnicodeDisplayDetermineEqualityAndHashing() throws {
        let composed = try name("é"), decomposed = try name("e\u{301}")
        XCTAssertEqual(composed.displayName, decomposed.displayName, "Swift String equality is canonically equivalent")
        XCTAssertNotEqual(composed, decomposed)
        let firstInvalid = try ProjectRawName(bytes: Data([255])), secondInvalid = try ProjectRawName(bytes: Data([254]))
        XCTAssertEqual(firstInvalid.displayName, secondInvalid.displayName)
        XCTAssertNotEqual(firstInvalid, secondInvalid)
        let values = [composed, decomposed, firstInvalid, secondInvalid, try name("A"), try name("a")]
        XCTAssertEqual(Set(values).count, 6)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: values.enumerated().map { ($0.element, $0.offset) }).count, 6)
        let grant = ProjectGrantID()
        let nodes = try values.map { try ProjectNodeID(grantID: grant, relativePath: ProjectRelativePath(components: [$0])) }
        XCTAssertEqual(Set(nodes).count, 6)
    }

    func testDisplayEscapesControlsWithoutChangingBytesOrBecomingIdentity() throws {
        let raw = Data([97, 1, 10, 127, 92, 98])
        let value = try ProjectRawName(bytes: raw)
        XCTAssertEqual(value.displayName, "a\\x01\\x0A\\x7F\\\\b")
        XCTAssertEqual(value.bytes, raw)
        XCTAssertEqual(try name("a\u{202E}b").displayName, "a\\u{202E}b")
        XCTAssertFalse(String(reflecting: try name("private-name")).contains("private-name"))
        let path = try ProjectRelativePath(components: [name("private-name")])
        XCTAssertFalse(String(reflecting: path).contains("private-name"))
        var exported = value.bytes; exported[0] = 122
        XCTAssertEqual(value.bytes, raw)
    }

    func testRawComponentValidationRejectsOnlyForbiddenFormsAndExactSizeOverflow() throws {
        for bytes in [Data(), Data([46]), Data([46, 46]), Data([0]), Data([97, 0]), Data([47, 97]), Data([97, 47, 98])] {
            XCTAssertThrowsError(try ProjectRawName(bytes: bytes)) { XCTAssertEqual($0 as? ProjectError, .invalidName) }
        }
        XCTAssertEqual(try name("...").bytes, Data("...".utf8))
        XCTAssertEqual(try name("\\name").bytes, Data("\\name".utf8), "Backslash is an ordinary macOS filename byte")
        XCTAssertEqual(try ProjectRawName(bytes: Data(repeating: 97, count: 1024)).bytes.count, 1024)
        XCTAssertEqual(try name(String(repeating: "é", count: 512)).bytes.count, 1024)
        XCTAssertThrowsError(try ProjectRawName(bytes: Data(repeating: 97, count: 1025))) { XCTAssertEqual($0 as? ProjectError, .nameByteLimit) }
    }

    func testRelativePathHasIndependentExactDepthAndRawByteLimits() throws {
        XCTAssertTrue(ProjectRelativePath.root.components.isEmpty)
        XCTAssertNil(ProjectRelativePath.root.parent)
        let tiny = try name("a"), large = try name(String(repeating: "a", count: 1024))
        XCTAssertEqual(try ProjectRelativePath(components: Array(repeating: tiny, count: 64)).components.count, 64)
        XCTAssertThrowsError(try ProjectRelativePath(components: Array(repeating: tiny, count: 65))) { XCTAssertEqual($0 as? ProjectError, .pathDepthLimit) }
        let exact = try ProjectRelativePath(components: Array(repeating: large, count: 16))
        XCTAssertEqual(exact.rawByteCount, 16 * 1024, "The contract counts component bytes, not separators")
        XCTAssertThrowsError(try exact.appending(tiny)) { XCTAssertEqual($0 as? ProjectError, .pathByteLimit) }
        XCTAssertEqual(try ProjectRelativePath.root.appending(tiny).parent, .root)
    }

    func testHiddenAndFixedExclusionsUseExactASCIIBytes() throws {
        let defaults = ProjectDirectoryFilter()
        XCTAssertFalse(defaults.showHidden)
        XCTAssertFalse(defaults.expandExcludedDirectories)
        XCTAssertFalse(defaults.includes(try name(".env")))
        XCTAssertTrue(ProjectDirectoryFilter(showHidden: true).includes(try name(".env")))
        for excluded in ["node_modules", ".git", ".build", "dist", "vendor"] {
            XCTAssertTrue(try name(excluded).isExcludedDirectoryName)
        }
        XCTAssertFalse(try name("DIST").isExcludedDirectoryName)
        XCTAssertFalse(try name("vendor-copy").isExcludedDirectoryName)
        XCTAssertFalse(try ProjectRawName(bytes: Data([255, 46])).isHidden)
    }

    private func name(_ string: String) throws -> ProjectRawName { try ProjectRawName(bytes: Data(string.utf8)) }
}
